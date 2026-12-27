defmodule AlterneraWeb.RequestLive.TestWord do
  @moduledoc """
  A person's word that a scenario's test is right, on the request's page
  (`Intakes.TestAgreements` has the rule): where each scenario stands in
  words and with a mark of its own, what a test does so that it can be
  judged without opening it, the button under an opened scenario, and the
  lines on the Next step card.

  The card says first whose turn it is and what they do, in the words of
  the one who reads it (`card/1`).

  When one person asks for the request and builds it, it has one
  button for all of them ("All 3 are right"). Someone who judges
  another's tests says it scenario by scenario, where they read them.
  """

  use AlterneraWeb, :html

  import AlterneraWeb.RequestLive.Components, only: [day: 1, person_name: 2]

  import AlterneraWeb.SpecsLive.Components,
    only: [plural: 2, proof_icon: 1, proof_note: 1, proof_tone: 1]

  alias Alternera.Intakes.AgreedInPlace
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.TestAgreements
  alias Alternera.MaskingAccess
  alias Alternera.Testing.PipelineTestVerdict
  alias AlterneraWeb.Components.AskAssistant
  alias AlterneraWeb.Components.AssertionBuilder
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  @shown_checks 5

  @doc """
  What the page needs of its reader: whether the rule holds here
  (`applies?`), whether they `may` say that a test is right, `whose` word
  it is (a name, for everyone else), whether it is this reader's own
  (`mine?`) and the one's who builds the request (`own?`), the
  requester's name when it would be in their place (`in_place`,
  `Intakes.AgreedInPlace`), their id (`me`), whether they build the request
  (`builds?`), and whether recorded values are `masked` for them.
  """
  @spec reader(struct(), map(), boolean()) :: map()
  def reader(request, user, can_build) do
    if TestAgreements.applies?(request) do
      may = TestAgreements.may_agree(request, user)
      who = TestAgreements.who(request)

      %{
        applies?: true,
        may: may in [:ok, :in_place],
        in_place: may == :in_place && person_name(request.requester, "the requester"),
        whose: whose(request),
        mine?: may == :in_place or (may == :ok and theirs?(who, user.id)),
        own?: match?({:builders, _ids}, who),
        me: user.id,
        builds?:
          if(request.assignee_id, do: request.assignee_id == user.id, else: can_build == true),
        masked: MaskingAccess.scope(user, request.tenant_id) != :unmasked
      }
    else
      nobody()
    end
  end

  @doc "`reader/3` where the rule does not hold, or before the page has read the request."
  @spec nobody() :: map()
  def nobody,
    do: %{
      applies?: false,
      may: false,
      in_place: false,
      whose: nil,
      mine?: false,
      own?: false,
      me: nil,
      builds?: false,
      masked: true
    }

  defp theirs?(:unknown, _me), do: false
  defp theirs?({:requester, id}, me), do: id == me
  defp theirs?({:builders, ids}, me), do: ids == [] or me in ids

  defp whose(request) do
    case TestAgreements.who(request) do
      {:requester, _id} ->
        person_name(request.requester, "the requester")

      {:builders, [id | _]} ->
        Enum.find_value(
          Submissions.members(request.tenant_id),
          "the builder",
          &(&1.id == id && &1.name)
        )

      {:builders, []} ->
        "the builder"

      # Not read: logged there, and nobody is offered the button.
      :unknown ->
        "the right person"
    end
  end

  # ── where a scenario stands ────────────────────────────────────────

  @doc "Every place that is not proven, in the order the proof card lists them."
  def not_proven,
    do: [:changed, :waiting, :note_waiting, :failing, :not_run, :no_test, :question]

  def standing_icon(:waiting), do: "hero-user"
  def standing_icon(:note_waiting), do: "hero-document-text"
  def standing_icon(:changed), do: "hero-exclamation-triangle"
  def standing_icon(:proven_by_note), do: "hero-check"
  def standing_icon(proof), do: proof_icon(proof)

  def standing_tone(standing) do
    if TestAgreements.proven?(standing), do: proof_tone(:proven), else: proof_tone(:failing)
  end

  @doc "Where the scenario stands, in the words beside its mark."
  def standing_note(%{standing: :waiting}), do: "Test not agreed on yet"
  def standing_note(%{standing: :note_waiting}), do: "Has a note, not seen yet"

  def standing_note(%{standing: :changed, changed: [], reworded?: true}),
    do: "Reworded since its test was agreed"

  def standing_note(%{standing: :changed}), do: "Test changed since it was agreed"
  def standing_note(%{standing: :proven_by_note}), do: "Proven by a note"
  def standing_note(%{standing: :failing, agreement: %{}}), do: "Test agreed, failing"
  def standing_note(%{standing: :not_run, agreement: %{}}), do: "Test agreed, not run yet"
  def standing_note(%{standing: proof}), do: proof_note(proof)

  # ── an opened scenario ─────────────────────────────────────────────

  attr :does, :map, required: true
  attr :masked, :boolean, required: true

  @doc "What a test sends and checks, in a few lines under its name."
  def test_does(assigns) do
    checks = checks(assigns.does.expectations, assigns.masked)

    assigns =
      assign(assigns,
        path: path(assigns.does.url),
        checks: Enum.take(checks, @shown_checks),
        more: length(checks) - @shown_checks
      )

    ~H"""
    <span class="mt-0.5 block text-xs text-gray-600 dark:text-gray-300" data-does>
      <span class="block font-mono break-all">Sends {@does.method} {@path}</span>
      <span :for={check <- @checks} class="block break-words">Checks: {check}</span>
      <span :if={@checks == []} class="block">Checks nothing yet</span>
      <span :if={@more > 0} class="block">and {plural(@more, "more check")}</span>
    </span>
    """
  end

  # The path alone: a query may hold a value the reader must not see.
  defp path(url) when is_binary(url), do: URI.parse(url).path || "/"
  defp path(_none), do: "a call"

  defp checks(%{} = group, masked) do
    own =
      for %{} = check <- List.wrap(group["assertions"]), check["enabled"] != false do
        name = check["type"] |> to_string() |> String.replace("_", " ")
        String.trim("#{name} #{AssertionBuilder.row_summary(check, masked)}")
      end

    own ++ Enum.flat_map(List.wrap(group["groups"]), &checks(&1, masked))
  end

  defp checks(_none, _masked), do: []

  attr :entry, :map, required: true
  attr :key, :string, required: true
  attr :word, :map, required: true

  @doc "Under an opened scenario: who agreed and when, or the question and its button."
  def word(assigns) do
    note? = assigns.entry.standing in [:note_waiting, :proven_by_note]

    assigns =
      assign(assigns,
        note?: note?,
        many?: Enum.count(assigns.entry.tests, & &1.name) > 1,
        ask?: TestAgreements.to_agree?(assigns.entry.standing)
      )

    ~H"""
    <div id={"request-scenario-word-#{@key}"} class="space-y-3">
      <.callout
        :if={@entry.standing == :changed}
        kind={:warning}
        id={"request-scenario-changed-#{@key}"}
      >
        <:title>{standing_note(@entry)}</:title>
        {@entry.agreement["name"]} agreed{in_place_words(@entry.agreement)} on {day(
          @entry.agreement["at"]
        )}. {changed_words(@entry)} It does not count as proven until it is agreed on again.
      </.callout>
      <p
        :if={@entry.agreement && not @ask? && @entry.standing not in [:no_test, :question]}
        class="text-sm text-gray-900 dark:text-gray-100"
        id={"request-scenario-agreed-#{@key}"}
      >
        <.icon name="hero-check-circle" class={["mr-1 h-4 w-4", standing_tone(:proven)]} />
        {agreed_words(@entry.agreement, @note?, @many?)}, {day(@entry.agreement["at"])}.
      </p>
      <div :if={@ask? and @word.may} class="flex flex-wrap items-center gap-3">
        <button
          type="button"
          id={"request-scenario-agree-#{@key}"}
          class="alternera-btn alternera-btn-primary alternera-btn-sm"
          phx-click="agree_test"
          phx-value-key={@key}
          phx-value-in-place={@word.in_place && "true"}
          data-confirm={@word.in_place && AgreedInPlace.question(@word.in_place, @note?)}
        >
          {agree_label(@note?, @many?)}
        </button>
        <button
          type="button"
          id={"request-scenario-ask-#{@key}"}
          class="alternera-link-btn text-sm"
          phx-click="tab"
          phx-value-tab="conversation"
        >
          Ask about it
        </button>
        <span class="alternera-page-note">{hint(@note?, @entry.proof)}</span>
        <p :if={@word.in_place} class="alternera-page-note w-full" data-in-place>
          It is {@word.in_place}'s word. You build this request, and no other tenant admin can say it, so you may in their place.
        </p>
      </div>
      <p
        :if={@ask? and not @word.may}
        class="alternera-page-note"
        id={"request-scenario-waits-#{@key}"}
      >
        Waiting for {@word.whose} to say that {waits_for(@note?, @many?)}.
      </p>
    </div>
    """
  end

  defp agreed_words(%{"in_place_of" => _} = agreement, _note?, _many?),
    do: "Agreed by #{agreement["name"]}#{in_place_words(agreement)}"

  defp agreed_words(%{"name" => name}, true, _many?), do: "#{name} has seen the note"
  defp agreed_words(%{"name" => name}, false, true), do: "#{name} said that these tests are right"
  defp agreed_words(%{"name" => name}, false, false), do: "#{name} said that this test is right"

  defp in_place_words(%{"in_place_of" => of}), do: ", who builds it, in place of #{of}"
  defp in_place_words(_agreement), do: ""

  defp agree_label(true, _many?), do: "I have seen the note"
  defp agree_label(false, true), do: "These tests are right"
  defp agree_label(false, false), do: "This test is right"

  defp waits_for(true, _many?), do: "they have seen the note"
  defp waits_for(false, true), do: "these tests are right"
  defp waits_for(false, false), do: "this test is right"

  defp hint(true, _proof), do: "No test proves this scenario: the note stands in for one."

  defp hint(false, :failing),
    do: "Does it check what the scenario says? It may still fail until the pipeline is built."

  defp hint(false, _proof), do: "Does it check what the scenario says?"

  defp changed_words(%{changed: [], reworded?: true}),
    do: "The scenario was reworded after that."

  defp changed_words(%{changed: changed, tests: tests}) do
    case for(test <- tests, test.id in changed, do: test.name) do
      [] -> "A test was taken off the scenario after that."
      [name] -> "\"#{name}\" was changed or added after that."
      names -> "#{length(names)} tests were changed or added after that."
    end
  end

  # ── the Next step card ─────────────────────────────────────────────

  @doc "Whether the card says whose turn it is: the rule holds, and the request is not built yet."
  @spec tells?(struct(), map() | nil) :: boolean()
  def tells?(request, view),
    do:
      view != nil and request.status in [:approved, :in_progress] and
        TestAgreements.applies?(request)

  attr :request, :map, required: true
  attr :view, :map, required: true
  attr :word, :map, required: true, doc: "`reader/3`"
  attr :can_build, :boolean, required: true
  attr :drafts, :list, required: true, doc: "the drafts the request holds, `%{draft, pipeline}`"
  attr :tenant_query, :map, required: true
  attr :ask_text, :string, required: true
  attr :ask_label, :string, required: true

  @doc """
  Whose turn it is and what they do, on the Next step card: a sentence for
  each thing the request waits for, the reader's own first, each with its
  button. The last one is who marks it as built, or that nothing is left.
  """
  def card(assigns) do
    entries = entries(assigns.view)
    turns = turns(assigns, entries)

    assigns =
      assign(assigns,
        turns: turns,
        lead: lead(entries, assigns.word),
        waits: Enum.count(entries, &TestAgreements.to_agree?(&1.standing)),
        first: Enum.count(entries, &(&1.standing in [:waiting, :note_waiting]))
      )

    ~H"""
    <div id="request-turns" class="space-y-3">
      <div
        :for={{turn, index} <- Enum.with_index(@turns)}
        id={"request-turn-#{turn.what}"}
        data-mine={to_string(turn.mine?)}
      >
        <p class={
          if index == 0,
            do: "text-base font-semibold text-gray-900 dark:text-white",
            else: "text-sm text-gray-700 dark:text-gray-200"
        }>
          {if index == 0, do: @lead}{turn.text}
        </p>
        <ul :if={turn.entries != []} class="mt-1.5 space-y-1 text-sm">
          <li :for={entry <- turn.entries} class="flex items-start gap-2">
            <.icon
              name={standing_icon(entry.standing)}
              class={["mt-0.5 h-4 w-4 shrink-0", standing_tone(entry.standing)]}
            />
            <button
              type="button"
              id={"request-turn-scenario-#{entry.id}"}
              class="alternera-link-btn text-left"
              phx-click="show_scenario"
              phx-value-key={entry.id}
            >
              {entry.text}
            </button>
          </li>
        </ul>
        <div :if={turn.what == :agree and @word.may} class="mt-2 flex flex-wrap gap-2">
          <button
            :if={@word.own? and @first > 0}
            type="button"
            id="request-agree-all"
            class="alternera-btn alternera-btn-primary alternera-btn-sm"
            phx-click="agree_all_tests"
          >
            {all_label(@first, @waits)}
          </button>
          <button
            type="button"
            id="request-agree-show"
            class={[
              "alternera-btn alternera-btn-sm",
              if(turn.mine? and not (@word.own? and @first > 0),
                do: "alternera-btn-primary",
                else: "alternera-btn-secondary"
              )
            ]}
            phx-click="show_waiting_tests"
          >
            Read {if @waits == 1, do: "it", else: "them"}
          </button>
        </div>
        <button
          :if={turn.what == :start and @can_build}
          type="button"
          id="request-next-step-go"
          class={[
            "alternera-btn alternera-btn-sm mt-2",
            if(turn.mine?, do: "alternera-btn-primary", else: "alternera-btn-secondary")
          ]}
          phx-click="start_building"
        >
          Start building
        </button>
        <AskAssistant.button
          :if={turn.what == :write and turn.mine?}
          id="request-agree-ask-tests"
          label={@ask_label}
          variant="secondary"
          size="small"
          class="mt-2 w-full justify-center"
          text={@ask_text}
        />
        <p :for={place <- places(turn, @drafts)} class="mt-2 text-sm">
          <.link
            id={"request-turn-pipeline-#{place.id}"}
            class="text-blue-600 dark:text-blue-400 hover:underline"
            navigate={pipeline_path(@tenant_query, @request.id, place)}
          >
            Open {if place.draft?, do: "the draft of "}{place.name}
          </.link>
        </p>
      </div>
    </div>
    """
  end

  # Every thing the request waits for: `%{what, mine?, text, entries}`, the
  # reader's own first. The first is the card's headline.
  defp turns(assigns, entries) do
    %{request: request, word: word} = assigns
    building? = request.status == :in_progress
    by = Enum.group_by(entries, & &1.standing)
    # Only a spec has features to place under (`Changes.LandInSpec`).
    unplaced = if assigns.view.spec, do: assigns.view.totals.unplaced, else: 0
    {off, not_run} = Enum.split_with(by[:not_run] || [], &(enabled(&1.tests) == []))

    open =
      [
        agree_turn(Enum.filter(entries, &TestAgreements.to_agree?(&1.standing)), word),
        question_turn(by[:question], request, word),
        write_turn(by[:no_test], request, word),
        request.status == :approved && start_turn(request, word),
        unplaced > 0 && place_turn(unplaced, request, word),
        building? && failing_turn(by[:failing], request, word),
        building? && run_turn(not_run, request, word),
        building? && off_turn(off, request, word),
        building? && draft_turn(assigns.drafts, request, word)
      ]
      |> Enum.filter(& &1)
      |> Enum.sort_by(&(not &1.mine?))

    open ++ if building?, do: [mark_turn(open, entries, assigns)], else: []
  end

  defp turn(what, mine?, text, entries \\ []),
    do: %{what: what, mine?: mine?, text: text, entries: entries}

  defp agree_turn([], _word), do: nil

  defp agree_turn(waiting, word) do
    {things, count} = things(waiting)
    notes? = Enum.all?(waiting, &(&1.tests == []))
    right = if count == 1, do: "it is right", else: "they are right"

    text =
      cond do
        word.in_place ->
          "#{things} #{wait(count)} for #{word.in_place}. You may answer in their place."

        word.mine? and notes? ->
          "#{things} #{wait(count)} for you to read."

        word.mine? ->
          "#{things} #{wait(count)} for you. Say whether #{right}."

        word.may ->
          "#{things} #{wait(count)} for #{word.whose}. As a tenant admin you may answer for them."

        notes? ->
          "#{capital(word.whose)} reads #{things}."

        true ->
          "#{capital(word.whose)} reads #{things} and says whether #{right}."
      end

    turn(:agree, word.mine?, text)
  end

  # "2 tests and 1 note", and how many that is.
  defp things(entries) do
    {notes, tested} = Enum.split_with(entries, &(&1.tests == []))
    tests = tested |> Enum.flat_map(& &1.tests) |> Enum.uniq_by(& &1.id) |> length()

    words =
      for {count, word} <- [{tests, "test"}, {length(notes), "note"}],
          count > 0,
          do: plural(count, word)

    {Enum.join(words, " and "), tests + length(notes)}
  end

  defp wait(1), do: "waits"
  defp wait(_count), do: "wait"

  defp question_turn(nil, _request, _word), do: nil

  defp question_turn(entries, request, word) do
    mine? = request.requester_id == word.me
    has = "#{plural(length(entries), "scenario")} #{has(entries)} an open question"

    text =
      if mine?,
        do: "#{has}. Answer it in the conversation.",
        else: "#{has}: #{person_name(request.requester, "the requester")} answers it."

    turn(:question, mine?, text, entries)
  end

  defp write_turn(nil, _request, _word), do: nil

  defp write_turn(entries, request, word) do
    has = "#{plural(length(entries), "scenario")} #{has(entries)} no test yet"
    it = if match?([_one], entries), do: "it", else: "them"

    text =
      if word.builds?,
        do: "#{has}. Write #{it}, or ask the assistant to.",
        else: "#{has}: #{who_builds(request)} writes #{it}."

    turn(:write, word.builds?, text, entries)
  end

  defp start_turn(request, word) do
    text =
      if word.builds?,
        do: "The request is approved. Start building it.",
        else: "The request is approved: #{builder(request)} starts building it."

    turn(:start, word.builds?, text)
  end

  defp place_turn(count, request, word) do
    it = if count == 1, do: "it", else: "them"

    is =
      "#{plural(count, "scenario")} #{if count == 1, do: "is", else: "are"} not under a feature yet"

    text =
      if word.builds?,
        do: "#{is}. Place #{it} under Features.",
        else: "#{is}: #{builder(request)} places #{it}."

    turn(:place, word.builds?, text)
  end

  defp failing_turn(nil, _request, _word), do: nil

  defp failing_turn(entries, request, word) do
    count = length(failing_tests(entries))
    {fail, pass} = if count == 1, do: {"fails", "it passes"}, else: {"fail", "they pass"}

    text =
      if word.builds?,
        do: "#{plural(count, "test")} #{fail}. Change the pipeline until #{pass}.",
        else:
          "#{plural(count, "test")} still #{fail}: #{who_builds(request)} makes #{if count == 1, do: "it", else: "them"} pass."

    turn(:failing, word.builds?, text, entries)
  end

  defp run_turn([], _request, _word), do: nil

  defp run_turn(entries, request, word) do
    count = length(tests_to_run(entries))
    {has, it} = if count == 1, do: {"has", "it"}, else: {"have", "them"}

    not_run =
      "#{plural(count, "test")} #{has} not run as #{if count == 1, do: "it is", else: "they are"} now"

    text =
      if word.builds?,
        do: "#{not_run}. Run #{it}.",
        else: "#{not_run}: #{who_builds(request)} runs #{it}."

    turn(:run, word.builds?, text, entries)
  end

  # Every test of the scenario is off: none of them can prove it.
  defp off_turn([], _request, _word), do: nil

  defp off_turn(entries, request, word) do
    {has, one} = if match?([_one], entries), do: {"has", "one"}, else: {"have", "one for each"}
    off = "#{plural(length(entries), "scenario")} #{has} only tests that are turned off"

    text =
      if word.builds?,
        do: "#{off}. Turn on #{one}.",
        else: "#{off}: #{who_builds(request)} turns on #{one}."

    turn(:off, word.builds?, text, entries)
  end

  defp draft_turn([], _request, _word), do: nil

  defp draft_turn(drafts, request, word) do
    names = Enum.map_join(drafts, " and ", & &1.pipeline.name)

    text =
      if word.builds?,
        do: "The change is still a draft of #{names}. Put it into the pipeline.",
        else:
          "The change is still a draft of #{names}: #{builder(request)} puts it into the pipeline."

    turn(:draft, word.builds?, text)
  end

  # Last: who marks it as built. Alone, it is the headline.
  defp mark_turn(open, entries, %{request: request, word: word, can_build: can_build}) do
    version = "version #{request.build_number + 1}"
    mine? = word.builds? and can_build

    who =
      cond do
        mine? -> "you mark"
        word.builds? -> "a tenant admin or a developer marks"
        true -> "#{builder(request)} marks"
      end

    text =
      cond do
        open != [] -> "After that #{who} #{version} as built."
        entries == [] -> "No scenario waits for a test. #{capital(who)} #{version} as built."
        mine? -> "Everything is proven. You can now mark #{version} as built."
        true -> "Everything is proven. #{capital(who)} #{version} as built."
      end

    turn(:mark, mine?, text)
  end

  # Said before the first sentence, once nothing waits for a word.
  defp lead(entries, word) do
    agreements =
      for %{agreement: %{} = agreement, standing: standing} <- entries,
          standing not in [:no_test, :question],
          do: agreement

    cond do
      agreements == [] or Enum.any?(entries, &TestAgreements.to_agree?(&1.standing)) -> nil
      Enum.all?(entries, &TestAgreements.proven?(&1.standing)) -> nil
      Enum.all?(agreements, &(&1["by"] == word.me)) -> "You have agreed on the tests. "
      true -> "The tests are agreed on. "
    end
  end

  defp enabled(tests), do: Enum.filter(tests, & &1.enabled)

  defp failing_tests(entries),
    do: tests(entries, &PipelineTestVerdict.failing?(&1.outcome))

  defp tests_to_run(entries), do: tests(entries, &(not &1.ran? or &1.outcome != :passed))

  defp tests(entries, wanted?) do
    entries
    |> Enum.flat_map(&enabled(&1.tests))
    |> Enum.uniq_by(& &1.id)
    |> Enum.filter(wanted?)
  end

  # The pipelines of the failing tests, for the one who changes them: the
  # request's draft where it holds one.
  defp places(%{what: :failing, mine?: true, entries: entries}, drafts) do
    held = MapSet.new(drafts, &to_string(&1.pipeline.id))

    for test <- entries |> failing_tests() |> Enum.uniq_by(& &1.pipeline_id),
        test.pipeline do
      id = to_string(test.pipeline_id)
      %{id: id, name: test.pipeline, draft?: MapSet.member?(held, id)}
    end
  end

  defp places(_turn, _drafts), do: []

  defp pipeline_path(tenant_query, request_id, place) do
    SystemsComponents.href(
      tenant_query,
      FlowComponents.flow_path(place.id),
      if(place.draft?, do: %{"request_draft" => request_id}, else: %{})
    )
  end

  defp has([_one]), do: "has"
  defp has(_entries), do: "have"

  defp builder(request), do: person_name(request.assignee, "the builder")

  defp who_builds(%{assignee: nil}), do: "the builder"
  defp who_builds(request), do: "#{builder(request)}, who builds this,"

  # A name starts a sentence as it is spelled: it may be an address.
  defp capital("the " <> rest), do: "The " <> rest
  defp capital("you " <> rest), do: "You " <> rest
  defp capital("a " <> rest), do: "A " <> rest
  defp capital(name), do: name

  # One changed since it was agreed on is not among them: it is read first.
  defp all_label(1, 1), do: "It is right"
  defp all_label(1, _waits), do: "The new one is right"
  defp all_label(2, 2), do: "Both are right"
  defp all_label(all, all), do: "All #{all} are right"
  defp all_label(first, _waits), do: "The #{first} new ones are right"

  @doc "The entries of the view that wait for a person's word."
  @spec waiting(map() | nil) :: [map()]
  def waiting(view), do: view |> entries() |> Enum.filter(&TestAgreements.to_agree?(&1.standing))

  @doc "Whether a scenario a build looks at is not proven; one in the spec already does not count."
  @spec pending_unproven?(map() | nil) :: boolean()
  def pending_unproven?(view),
    do: view |> entries() |> Enum.any?(&(not TestAgreements.proven?(&1.standing)))

  defp entries(nil), do: []

  defp entries(view),
    do: for(feature <- view.features, %{seen: _} = e <- feature.scenarios, do: e)
end
