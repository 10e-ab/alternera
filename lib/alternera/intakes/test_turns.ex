defmodule Alternera.Intakes.TestTurns do
  @moduledoc """
  Whose turn it is with the tests that prove a request's scenarios
  (`Intakes.TestAgreements` has the rule), said to the one who reads it
  (`reader/3`): `turns/3` gives what the tests wait for, a sentence each.

  The request's page draws them (`AlterneraWeb.RequestLive.TestWord`), and
  the request's steps are made of them (`Intakes.Steps`).
  """

  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.TestAgreements
  alias Alternera.MaskingAccess
  alias Alternera.Testing.PipelineTestVerdict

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

  @doc "Whether the card says whose turn it is: the rule holds, and the request is not built yet."
  @spec tells?(struct(), map() | nil) :: boolean()
  def tells?(request, view),
    do:
      view != nil and request.status in [:approved, :in_progress] and
        TestAgreements.applies?(request)

  @doc """
  What the scenarios' tests wait for, `%{what, mine?, text, entries}` each:
  a word on them (`:agree`), an open question, a test to write, a feature
  to place under, a failing test, one that cannot run, one that fails until its draft is changed
  (`:before_change`), one not run, one that is off. `:any` is
  there while a scenario needs a test at all.
  """
  @spec turns(struct(), map(), map()) :: [map()]
  def turns(request, view, word) do
    entries = entries(view)
    by = Enum.group_by(entries, & &1.standing)
    # Only a spec has features to place under (`Changes.LandInSpec`).
    unplaced = if view.spec, do: view.totals.unplaced, else: 0
    {off, not_run} = Enum.split_with(by[:not_run] || [], &(enabled(&1.tests) == []))

    Enum.filter(
      [
        entries != [] && turn(:any, false, nil),
        agree_turn(Enum.filter(entries, &TestAgreements.to_agree?(&1.standing)), word),
        question_turn(by[:question], request, word),
        write_turn(by[:no_test], request, word),
        unplaced > 0 && place_turn(unplaced, request, word),
        failing_turn(by[:failing], request, word),
        cannot_run_turn(by[:cannot_run], request, word),
        before_change_turn(by[:before_change], word),
        run_turn(not_run, request, word),
        off_turn(off, request, word)
      ],
      & &1
    )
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
        do:
          "#{plural(count, "test")} #{fail}. Change the pipeline until #{pass}: " <>
            "saving it runs its tests and stores the result this counts.",
        else:
          "#{plural(count, "test")} still #{fail}: #{who_builds(request)} makes #{if count == 1, do: "it", else: "them"} pass."

    turn(:failing, word.builds?, text, entries)
  end

  defp cannot_run_turn(nil, _request, _word), do: nil

  # The test is what lacks something, not the pipeline: changing the
  # pipeline until it passes would be the wrong work.
  defp cannot_run_turn(entries, request, word) do
    count = entries |> failing_tests() |> length()
    it = if count == 1, do: "it", else: "them"

    text =
      if word.builds?,
        do: "#{plural(count, "test")} cannot run. Open #{it} to see what is missing.",
        else: "#{plural(count, "test")} cannot run: #{who_builds(request)} repairs #{it}."

    turn(:cannot_run, word.builds?, text, entries)
  end

  # Agreed on, and the draft is as it was taken: what the change is for.
  defp before_change_turn(nil, _word), do: nil

  defp before_change_turn(entries, word) do
    count = length(failing_tests(entries))
    {fails, it} = if count == 1, do: {"fails", "it"}, else: {"fail", "they"}

    turn(
      :before_change,
      word.builds?,
      "#{plural(count, "test")} #{fails} until the draft is changed, as #{it} should.",
      entries
    )
  end

  defp run_turn([], _request, _word), do: nil

  defp run_turn(entries, request, word) do
    count = length(tests_to_run(entries))
    {has, it} = if count == 1, do: {"has", "it"}, else: {"have", "them"}

    not_run =
      "#{plural(count, "test")} #{has} not run as #{if count == 1, do: "it is", else: "they are"} now"

    text =
      if word.builds?,
        do: "#{not_run}. Run #{it} with Run and save on the Tests tab.",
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

  defp enabled(tests), do: Enum.filter(tests, & &1.enabled)

  @doc "The failing tests of the scenarios, once each."
  def failing_tests(entries),
    do: tests(entries, &PipelineTestVerdict.failing?(&1.outcome))

  @doc "The tests of `entries` with no stored result of them as they are now."
  @spec tests_to_run([map()]) :: [map()]
  def tests_to_run(entries), do: tests(entries, &(not &1.ran? or &1.outcome != :passed))

  defp tests(entries, wanted?) do
    entries
    |> Enum.flat_map(&enabled(&1.tests))
    |> Enum.uniq_by(& &1.id)
    |> Enum.filter(wanted?)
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

  @doc "The entries of the view that wait for a person's word."
  @spec waiting(map() | nil) :: [map()]
  def waiting(view), do: view |> entries() |> Enum.filter(&TestAgreements.to_agree?(&1.standing))

  @doc "Whether a scenario a build looks at is not proven; one in the spec already does not count."
  @spec pending_unproven?(map() | nil) :: boolean()
  def pending_unproven?(view),
    do: view |> entries() |> Enum.any?(&(not TestAgreements.proven?(&1.standing)))

  @doc "Whether the request changes scenarios and every one of them is proven."
  @spec all_proven?(map() | nil) :: boolean()
  def all_proven?(view), do: entries(view) != [] and not pending_unproven?(view)

  @doc "The scenarios of the view that a build looks at."
  @spec entries(map() | nil) :: [map()]
  def entries(nil), do: []

  def entries(view),
    do: for(feature <- view.features, %{seen: _} = e <- feature.scenarios, do: e)

  defp plural(1, word), do: "1 #{word}"
  defp plural(count, word), do: "#{count} #{word}s"

  defp person_name(nil, nobody), do: nobody
  defp person_name(user, _nobody), do: Submissions.user_name(user)
end
