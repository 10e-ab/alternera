defmodule Alternera.Proxy.DatabaseHealth.OutageMail.RulesTest do
  use ExUnit.Case, async: true

  alias Alternera.Proxy.DatabaseHealth.OutageMail.Rules

  @start ~U[2027-01-01 12:00:00Z]

  # The kinds of mail sent for `steps`, each `{seconds since the start, state}`
  # or with how full the spool is, and the state after them.
  defp run(steps, state \\ Rules.new(@start)) do
    {state, mails} =
      Enum.reduce(steps, {state, []}, fn step, {state, mails} ->
        {at, seen, full} = with {at, seen} <- step, do: {at, seen, 0}
        {state, more} = Rules.look(state, seen, full, DateTime.add(@start, at))
        {state, mails ++ more}
      end)

    {state, mails}
  end

  defp kinds({_state, mails}), do: Enum.map(mails, & &1.kind)

  test "an outage is told of after a minute, and its end after another" do
    steps = [{10, :offline}, {60, :offline}]
    assert kinds(run(steps)) == []
    assert {_state, [%{kind: :offline, away_since: since}]} = run(steps ++ [{70, :offline}])
    assert since == DateTime.add(@start, 10)

    later = steps ++ [{70, :offline}, {500, :offline}, {600, :online}, {650, :online}]
    assert kinds(run(later)) == [:offline]
    assert kinds(run(later ++ [{660, :online}, {900, :online}])) == [:offline, :back]
  end

  test "one that lasts less than a minute is told of in neither way" do
    assert kinds(run([{10, :offline}, {50, :online}, {200, :online}])) == []
  end

  test "another state of the same outage is told of, and ends it once" do
    steps = [{0, :offline}, {60, :offline}, {70, :cannot_save}, {130, :cannot_save}]
    assert kinds(run(steps)) == [:offline, :cannot_save]

    assert kinds(run(steps ++ [{140, :online}, {200, :online}])) == [
             :offline,
             :cannot_save,
             :back
           ]
  end

  test "the same state twice within the hour is held back, and counted in the next" do
    steps =
      [{0, :offline}, {60, :offline}, {70, :cannot_save}, {130, :cannot_save}] ++
        [{140, :offline}, {200, :offline}]

    assert kinds(run(steps)) == [:offline, :cannot_save]

    {_state, mails} =
      run(
        steps ++ [{210, :cannot_save}, {280, :cannot_save}, {4_000, :offline}, {4_060, :offline}]
      )

    assert [%{kind: :offline, held_back: 1}] = Enum.drop(mails, 2)
  end

  test "the third change within an hour says that it is unstable, and then one an hour" do
    steps = [{0, :offline}, {60, :offline}, {70, :online}, {130, :online}, {200, :offline}]
    assert kinds(run(steps)) == [:offline, :back, :unstable]

    more = [{300, :offline}, {400, :online}, {500, :online}, {3_000, :offline}, {3_700, :offline}]
    assert kinds(run(steps ++ more)) == [:offline, :back, :unstable]
    again = steps ++ more ++ [{3_800, :offline}]
    assert kinds(run(again)) == [:offline, :back, :unstable, :unstable]

    {state, _mails} = ended = run(again ++ [{6_601, :offline}])
    assert List.last(kinds(ended)) == :steady
    refute state.unstable?
    # It is still away, which has been told, so its return is told of too.
    assert kinds(run([{6_700, :online}, {6_760, :online}], state)) == [:back]
  end

  test "a full spool is told of once, until it has been emptier" do
    assert kinds(run([{0, :online, 79}])) == []
    steps = [{0, :online, 80}, {10, :online, 79}, {20, :online, 81}]
    assert kinds(run(steps)) == [:spool]
    assert kinds(run(steps ++ [{30, :online, 69}, {40, :online, 90}])) == [:spool]
    later = steps ++ [{30, :online, 69}, {40, :online, 90}, {50, :online, 60}]

    assert {_state, [_first, %{kind: :spool, held_back: 1}]} =
             run(later ++ [{3_700, :online, 90}])
  end
end
