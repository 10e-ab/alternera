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

  import AlterneraWeb.RequestLive.Components, only: [day: 1]

  import AlterneraWeb.SpecsLive.Components,
    only: [plural: 2, proof_icon: 1, proof_note: 1, proof_tone: 1]

  alias Alternera.Intakes.AgreedInPlace
  alias Alternera.Intakes.TestAgreements
  alias Alternera.Intakes.TestTurns
  alias AlterneraWeb.Components.AskAssistant
  alias AlterneraWeb.Components.AssertionBuilder
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.RequestLive.Builder
  alias AlterneraWeb.RequestLive.Features
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  @shown_checks 5

  @doc "`Intakes.TestTurns.reader/3`."
  defdelegate reader(request, user, can_build), to: TestTurns

  @doc "`Intakes.TestTurns.nobody/0`."
  defdelegate nobody(), to: TestTurns

  # ── where a scenario stands ────────────────────────────────────────

  @doc "Every place that is not proven, in the order the proof card lists them."
  def not_proven,
    do: [
      :changed,
      :waiting,
      :note_waiting,
      :failing,
      :cannot_run,
      :not_run,
      :no_test,
      :question,
      :before_change
    ]

  def standing_icon(:waiting), do: "hero-user"
  def standing_icon(:note_waiting), do: "hero-document-text"
  def standing_icon(:changed), do: "hero-exclamation-triangle"
  def standing_icon(:before_change), do: "hero-clock"
  def standing_icon(:proven_by_note), do: "hero-check"
  def standing_icon(proof), do: proof_icon(proof)

  @doc "The mark's colour. Before the building starts (`early`) a test that is missing is no alarm."
  def standing_tone(standing, early \\ false)

  def standing_tone(standing, true) when standing not in [:proven, :proven_by_note, :question],
    do: "text-gray-500 dark:text-gray-400"

  # A test that waits for the draft to be changed is as it should be.
  def standing_tone(:before_change, _early), do: "text-gray-500 dark:text-gray-400"

  def standing_tone(:cannot_run, _early), do: proof_tone(:cannot_run)

  def standing_tone(standing, _early) do
    if TestAgreements.proven?(standing), do: proof_tone(:proven), else: proof_tone(:failing)
  end

  @doc "Where the scenario stands, in the words beside its mark."
  def standing_note(%{standing: :waiting}), do: "Test not agreed on yet"
  def standing_note(%{standing: :note_waiting}), do: "Has a note, not seen yet"

  def standing_note(%{standing: :changed, changed: [], reworded?: true}),
    do: "Reworded since its test was agreed"

  def standing_note(%{standing: :changed}), do: "Test changed since it was agreed"
  def standing_note(%{standing: :proven_by_note}), do: "Proven by a note"
  def standing_note(%{standing: :before_change}), do: before_change()
  def standing_note(%{standing: :failing, agreement: %{}}), do: "Test agreed, failing"
  def standing_note(%{standing: :cannot_run, agreement: %{}}), do: "Test agreed, cannot run"
  def standing_note(%{standing: :not_run, agreement: %{}}), do: "Test agreed, not run yet"
  def standing_note(%{standing: proof}), do: proof_note(proof)

  @doc "What a test that fails before its draft is changed says of itself."
  def before_change, do: "Fails until the draft is changed"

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
        <span class="alternera-page-note">{hint(@note?, @entry)}</span>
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

  defp hint(true, _entry), do: "No test proves this scenario: the note stands in for one."

  defp hint(false, %{before_change?: true}),
    do: "Does it check what the scenario says? It fails until the draft is changed, as it should."

  defp hint(false, %{proof: :failing}),
    do: "Does it check what the scenario says? It may still fail until the pipeline is built."

  defp hint(false, _entry), do: "Does it check what the scenario says?"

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

  @doc "`Intakes.TestTurns.tells?/2`."
  defdelegate tells?(request, view), to: TestTurns

  @doc "`Intakes.TestTurns.turns/3`."
  defdelegate turns(request, view, word), to: TestTurns

  attr :turn, :map, required: true, doc: "one of `turns/3`"
  attr :request, :map, required: true
  attr :view, :map, required: true
  attr :word, :map, required: true, doc: "`reader/3`"
  attr :drafts, :list, required: true, doc: "the drafts the request holds, `%{draft, pipeline}`"
  attr :tenant_query, :map, required: true
  attr :main, :boolean, required: true, doc: "whether it is what the reader does next"

  @doc "A turn's scenarios and its buttons, under its sentence on the Next step card."
  def turn_body(assigns) do
    entries = entries(assigns.view)
    missing = Features.unproven(assigns.view)
    places = places(assigns.turn, assigns.drafts)

    assigns =
      assign(assigns,
        waits: Enum.count(entries, &TestAgreements.to_agree?(&1.standing)),
        first: Enum.count(entries, &(&1.standing in [:waiting, :note_waiting])),
        ask_text: Builder.tests_prompt(assigns.request, missing),
        ask_label: Features.ask_label(missing),
        places: Enum.with_index(places),
        look: "alternera-btn alternera-btn-sm mt-2 " <> look(assigns.main)
      )

    ~H"""
    <div id={"request-turn-#{@turn.what}"} data-mine={to_string(@turn.mine?)}>
      <ul :if={@turn.entries != []} class="mt-1.5 space-y-1 text-sm">
        <li :for={entry <- @turn.entries}>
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
      <div :if={@turn.what == :agree and @word.may} class="flex flex-wrap gap-2">
        <button
          :if={@word.own? and @first > 0}
          type="button"
          id="request-agree-all"
          class={@look}
          phx-click="agree_all_tests"
        >
          {all_label(@first, @waits)}
        </button>
        <button
          type="button"
          id="request-agree-show"
          class={[
            "alternera-btn alternera-btn-sm mt-2",
            look(@main and not (@word.own? and @first > 0))
          ]}
          phx-click="show_waiting_tests"
        >
          Read {if @waits == 1, do: "it", else: "them"}
        </button>
      </div>
      <AskAssistant.button
        :if={@turn.what == :write and @turn.mine?}
        id="request-agree-ask-tests"
        label={@ask_label}
        variant={if @main, do: "primary", else: "secondary"}
        size="small"
        class="mt-2"
        text={@ask_text}
      />
      <button
        :if={@turn.what == :question and @turn.mine?}
        type="button"
        id="request-turn-conversation"
        class={@look}
        phx-click="tab"
        phx-value-tab="conversation"
      >
        Open the conversation
      </button>
      <button
        :if={(@turn.what in [:place, :off] or (@turn.what == :run and @places == [])) and @turn.mine?}
        type="button"
        id="request-turn-features"
        class={@look}
        phx-click="tab"
        phx-value-tab="features"
      >
        Open Features
      </button>
      <.link
        :for={{place, index} <- @places}
        id={"request-turn-pipeline-#{place.id}"}
        class={[
          "alternera-btn alternera-btn-sm mt-2",
          look(@main and index == 0 and @turn.what != :write)
        ]}
        navigate={pipeline_path(@tenant_query, @request.id, place)}
      >
        {if @turn.what == :write, do: "Write it in", else: "Open"} {if place.draft?,
          do: "the draft of "}{place.name}
      </.link>
    </div>
    """
  end

  defp look(true), do: "alternera-btn-primary"
  defp look(_other), do: "alternera-btn-secondary"

  # The pipelines of the tests to change, run or write, for the one who
  # does it: the request's draft where it holds one. A test to write has no
  # pipeline yet: it is written in one of the drafts.
  defp places(%{what: :write, mine?: true}, drafts),
    do: for(%{pipeline: pipeline} <- drafts, do: place(pipeline.id, pipeline.name, true))

  defp places(%{what: what, mine?: true, entries: entries}, drafts)
       when what in [:failing, :cannot_run, :run] do
    held = MapSet.new(drafts, &to_string(&1.pipeline.id))

    tests =
      if what in [:failing, :cannot_run],
        do: TestTurns.failing_tests(entries),
        else: TestTurns.tests_to_run(entries)

    for test <- Enum.uniq_by(tests, & &1.pipeline_id),
        test.pipeline do
      place(
        test.pipeline_id,
        test.pipeline,
        MapSet.member?(held, to_string(test.pipeline_id))
      )
    end
  end

  defp places(_turn, _drafts), do: []

  defp place(id, name, draft?), do: %{id: to_string(id), name: name, draft?: draft?}

  # On its Tests tab, where a test is written, run and stored.
  defp pipeline_path(tenant_query, request_id, place) do
    params = %{"pipeline_tab" => "tests"}

    SystemsComponents.href(
      tenant_query,
      FlowComponents.flow_path(place.id),
      if(place.draft?, do: Map.put(params, "request_draft", request_id), else: params)
    )
  end

  # One changed since it was agreed on is not among them: it is read first.
  defp all_label(1, 1), do: "It is right"
  defp all_label(1, _waits), do: "The new one is right"
  defp all_label(2, 2), do: "Both are right"
  defp all_label(all, all), do: "All #{all} are right"
  defp all_label(first, _waits), do: "The #{first} new ones are right"

  @doc "`Intakes.TestTurns.waiting/1`."
  defdelegate waiting(view), to: TestTurns

  @doc "`Intakes.TestTurns.pending_unproven?/1`."
  defdelegate pending_unproven?(view), to: TestTurns

  @doc "`Intakes.TestTurns.all_proven?/1`."
  defdelegate all_proven?(view), to: TestTurns

  defp entries(view), do: TestTurns.entries(view)
end
