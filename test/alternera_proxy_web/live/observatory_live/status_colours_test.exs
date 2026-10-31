defmodule AlterneraProxyWeb.ObservatoryLive.StatusColoursTest do
  @moduledoc """
  The Observatory's outcome colours stay safe for red-green colour
  blindness: a pass and a fix sky blue, a failure and a regression orange,
  an error fuchsia. No outcome is green or red.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.ObservatoryLive.StatusColours

  test "pass and fail are the sky and orange pair, an error fuchsia" do
    for s <- [:passed, :pass], do: assert(StatusColours.status_pill(s) == "alternera-pill-sky")
    for s <- [:failed, :fail], do: assert(StatusColours.status_pill(s) == "alternera-pill-orange")
    assert StatusColours.status_pill(:error) == "alternera-pill-fuchsia"
    assert StatusColours.status_pill(:cancelled) == "alternera-pill-gray"
  end

  test "a regression looks like a failure and a fix like a pass" do
    assert StatusColours.change_pill(:regression) == StatusColours.status_pill(:failed)
    assert StatusColours.change_pill(:fixed) == StatusColours.status_pill(:passed)
  end

  test "no outcome is coloured green or red" do
    classes =
      Enum.map(
        ~w(passed pass failed fail error running pending skip)a,
        &StatusColours.status_pill/1
      ) ++
        Enum.map(~w(regression fixed changed added removed)a, &StatusColours.change_pill/1) ++
        Enum.map(~w(regression fixed)a, &StatusColours.change_row/1) ++
        Enum.map(~w(improved regressed)a, &StatusColours.direction_text/1) ++
        Enum.flat_map([:failing, :fixed], &Tuple.to_list(StatusColours.list_text(&1)))

    refute Enum.any?(classes, &(&1 =~ ~r/(green|red|emerald)-/))
  end
end
