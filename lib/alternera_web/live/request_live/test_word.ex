defmodule AlterneraWeb.RequestLive.TestWord do
  @moduledoc """
  A person's word that a scenario's test is right, on the request's page
  (`Intakes.TestAgreements` has the rule): where each scenario stands in
  words and with a mark of its own, what a test does so that it can be
  judged without opening it, the button under an opened scenario, and the
  lines on the Next step card.

  When one person asks for the request and builds it, the card has one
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
  alias AlterneraWeb.Components.AskAssistant
  alias AlterneraWeb.Components.AssertionBuilder

  @shown_checks 5

  @doc """
  What the page needs of its reader: whether they `may` say that a test is
  right, `whose` word it is (a name, for everyone else), whether that is
  the one who builds it (`own?`), the requester's name when it would be in
  their place (`in_place`, `Intakes.AgreedInPlace`), and whether recorded values are
  `masked` for the reader.
  """
  @spec reader(struct(), map()) :: map()
  def reader(request, user) do
    if TestAgreements.applies?(request) do
      may = TestAgreements.may_agree(request, user)

      %{
        may: may in [:ok, :in_place],
        in_place: may == :in_place && person_name(request.requester, "the requester"),
        whose: whose(request),
        own?: match?({:builders, _ids}, TestAgreements.who(request)),
        masked: MaskingAccess.scope(user, request.tenant_id) != :unmasked
      }
    else
      %{may: false, in_place: false, whose: nil, own?: false, masked: true}
    end
  end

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

  attr :request, :map, required: true
  attr :view, :map, required: true
  attr :word, :map, required: true
  attr :missing, :list, required: true, doc: "`Features.unproven/1`"
  attr :ask_text, :string, required: true
  attr :ask_label, :string, required: true
  attr :builder, :boolean, required: true

  @doc """
  What the tests wait for, on the Next step card: the reader's word, or
  someone else's; and, before the build starts, the tests still to write.
  """
  def card(assigns) do
    entries = entries(assigns.view)
    first = Enum.filter(entries, &(&1.standing in [:waiting, :note_waiting]))

    assigns =
      assign(assigns,
        waits: Enum.count(entries, &TestAgreements.to_agree?(&1.standing)),
        first: length(first),
        write: assigns.builder and assigns.request.status == :approved and assigns.missing != []
      )

    ~H"""
    <div :if={@waits > 0 or @write} class="mt-3" id="request-agree">
      <%= cond do %>
        <% @waits > 0 and @word.may -> %>
          <p class="text-sm" id="request-agree-waits">
            {if @waits == 1,
              do: "1 scenario waits for your word on its test.",
              else: "#{@waits} scenarios wait for your word on their tests."}
          </p>
          <div class="mt-2 flex flex-wrap gap-2">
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
                if(@word.own? and @first > 0,
                  do: "alternera-btn-secondary",
                  else: "alternera-btn-primary"
                )
              ]}
              phx-click="show_waiting_tests"
            >
              Read {if @waits == 1, do: "it", else: "them"}
            </button>
          </div>
        <% @waits > 0 -> %>
          <p class="text-sm" id="request-agree-others">
            {if @waits == 1, do: "1 scenario waits", else: "#{@waits} scenarios wait"} for {@word.whose} to say that the test is right.
          </p>
        <% true -> %>
      <% end %>
      <AskAssistant.button
        :if={@write}
        id="request-agree-ask-tests"
        label={@ask_label}
        variant="secondary"
        size="small"
        class="mt-2 w-full justify-center"
        text={@ask_text}
      />
    </div>
    """
  end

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
