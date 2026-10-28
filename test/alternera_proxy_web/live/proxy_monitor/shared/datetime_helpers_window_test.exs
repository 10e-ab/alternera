defmodule AlterneraProxyWeb.ProxyMonitor.Shared.DatetimeHelpersWindowTest do
  @moduledoc """
  `window/6` is the one place a time-range control becomes a window, and it
  exists because four tabs worked it out for themselves and three of them got
  it wrong identically: they parsed with `DateTime.from_iso8601/1`, which
  demands a UTC offset that a `datetime-local` control never sends, so every
  custom range silently became a fixed recent lookback. They also reduced the
  range to a duration and re-anchored it at now, losing where the user put it.

  A filter oracle cannot catch either: the list query and the live predicate
  read the same window, so they agree while both are wrong.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.ProxyMonitor.Shared.DatetimeHelpers

  # What a datetime-local control actually submits.
  @from "2026-09-19T09:00"
  @to "2026-09-19T10:00"

  describe "a custom range" do
    test "is honoured where the user put it, not merely as a length" do
      {from, to} = DatetimeHelpers.window(:custom, @from, @to, "Etc/UTC", nil, 60)

      assert from == ~U[2026-09-19 09:00:00Z]
      assert to == ~U[2026-09-19 10:00:00Z]
    end

    test "accepts the seconds-bearing form as well" do
      {from, to} =
        DatetimeHelpers.window(:custom, @from <> ":00", @to <> ":00", "Etc/UTC", nil, 60)

      assert from == ~U[2026-09-19 09:00:00Z]
      assert to == ~U[2026-09-19 10:00:00Z]
    end

    test "reads the values in the viewer's zone rather than as UTC" do
      {from, _to} = DatetimeHelpers.window(:custom, @from, @to, "Europe/Stockholm", nil, 60)

      # 09:00 in Stockholm is 07:00 UTC in September.
      assert from == ~U[2026-09-19 07:00:00Z]
    end

    test "falls back to the default lookback when an end is missing or unparseable" do
      now = DateTime.utc_now()

      for {from_value, to_value} <- [{@from, ""}, {"", @to}, {"not a date", @to}] do
        {from, to} = DatetimeHelpers.window(:custom, from_value, to_value, "Etc/UTC", nil, 30)

        assert DateTime.diff(to, from, :minute) == 30
        assert abs(DateTime.diff(to, now)) < 5
      end
    end
  end

  describe "a relative lookback" do
    test "ends now and reaches back the given number of minutes" do
      now = DateTime.utc_now()
      {from, to} = DatetimeHelpers.window(45, "", "", "Etc/UTC", nil, 60)

      assert DateTime.diff(to, from, :minute) == 45
      assert abs(DateTime.diff(to, now)) < 5
    end
  end

  describe "while paused" do
    @anchor ~U[2026-09-19 12:00:00Z]

    test "a lookback is pinned to the anchor at both ends" do
      {from, to} = DatetimeHelpers.window(60, "", "", "Etc/UTC", @anchor, 60)

      assert to == @anchor
      assert from == ~U[2026-09-19 11:00:00Z]
    end

    test "a custom range's upper bound is capped at the anchor" do
      {_from, to} =
        DatetimeHelpers.window(:custom, @from, "2026-09-19T23:00", "Etc/UTC", @anchor, 60)

      assert to == @anchor
    end

    test "a custom range that ends before the anchor is left alone" do
      {_from, to} = DatetimeHelpers.window(:custom, @from, @to, "Etc/UTC", @anchor, 60)

      assert to == ~U[2026-09-19 10:00:00Z]
    end
  end

  describe "id bounds" do
    test "a window becomes a UUIDv7 floor and ceiling" do
      {from_id, to_id} =
        DatetimeHelpers.id_bounds({~U[2026-09-19 09:00:00Z], ~U[2026-09-19 10:00:00Z]})

      assert from_id < to_id
      # The floor zeroes the random tail, the ceiling maxes it.
      assert String.ends_with?(from_id, "000000000000")
      assert String.ends_with?(to_id, "ffffffffffff")
    end

    test "an id inside the bounds is admitted and one past the ceiling is not" do
      bounds = DatetimeHelpers.id_bounds({~U[2026-09-19 09:00:00Z], ~U[2026-09-19 10:00:00Z]})
      {inside, _} = DatetimeHelpers.id_bounds({~U[2026-09-19 09:30:00Z], nil})
      {after_end, _} = DatetimeHelpers.id_bounds({~U[2026-09-19 10:30:00Z], nil})
      {before_start, _} = DatetimeHelpers.id_bounds({~U[2026-09-19 08:30:00Z], nil})

      assert DatetimeHelpers.within_id_bounds?(inside, bounds)
      refute DatetimeHelpers.within_id_bounds?(after_end, bounds)
      refute DatetimeHelpers.within_id_bounds?(before_start, bounds)
    end

    test "an unbounded window admits anything" do
      assert DatetimeHelpers.within_id_bounds?("01a0be53-59cb-7f36-8459-f00205aba1b1", {nil, nil})

      assert DatetimeHelpers.within_id_bounds?(
               "01a0be53-59cb-7f36-8459-f00205aba1b1",
               nil |> DatetimeHelpers.id_bounds()
             )
    end
  end
end
