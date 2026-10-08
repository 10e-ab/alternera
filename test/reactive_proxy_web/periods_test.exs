defmodule ReactiveProxyWeb.PeriodsTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  require Logger

  alias ReactiveProxy.LocalTime
  alias ReactiveProxyWeb.Periods
  alias ReactiveProxyWeb.ProxyMonitor.Shared.DatetimeHelpers

  @tz "Europe/Stockholm"

  describe "LocalTime" do
    test "a day starts at the viewer's midnight, also on the days the clocks change" do
      assert LocalTime.day_start(~D[2026-10-08], @tz) == ~U[2026-10-07 22:00:00Z]
      # Summer time starts: a 23-hour day.
      assert LocalTime.day_start(~D[2026-03-29], @tz) == ~U[2026-03-28 23:00:00Z]
      assert LocalTime.day_start(~D[2026-03-30], @tz) == ~U[2026-03-29 22:00:00Z]
      # Summer time ends: a 25-hour day.
      assert LocalTime.day_start(~D[2026-10-25], @tz) == ~U[2026-10-24 22:00:00Z]
      assert LocalTime.day_start(~D[2026-10-26], @tz) == ~U[2026-10-25 23:00:00Z]
    end

    test "a week starts on Monday and a month on the first" do
      assert LocalTime.first_day(:week, ~D[2026-10-08]) == ~D[2026-10-05]
      assert LocalTime.first_day(:month, ~D[2026-10-08]) == ~D[2026-10-01]
      assert LocalTime.shift(:month, ~D[2026-01-01], -1) == ~D[2025-12-01]
    end
  end

  describe "range_value/1" do
    test "reads the ranges a form or URL carries" do
      assert Periods.range_value("today") == :today
      assert Periods.range_value("custom") == :custom
      assert Periods.range_value("60") == 60
    end

    test "caps a rolling range at Last 30 days and drops what is not one" do
      assert Periods.range_value("43200") == 43_200
      assert Periods.range_value("52560000") == Periods.max_minutes()
      assert Periods.range_value("0") == nil
      assert Periods.range_value("60abc") == nil
    end

    test "the tabs' parser caps a rolling range the same way" do
      assert DatetimeHelpers.parse_time_range("52560000", 60) == Periods.max_minutes()
      assert DatetimeHelpers.parse_time_range("480", 60) == 480
    end
  end

  describe "parse_anchor/3" do
    test "names a period by its first day, nil for the current one" do
      assert Periods.parse_anchor(:week, "2026-09-30", @tz) == ~D[2026-09-28]
      assert Periods.parse_anchor(:month, "2026-09-30", @tz) == ~D[2026-09-01]

      today = LocalTime.today(@tz)
      assert Periods.parse_anchor(:today, Date.to_iso8601(today), @tz) == nil
    end

    test "takes a rolling range's end to the minute while it is past" do
      assert Periods.parse_anchor(60, "2026-10-01T10:15:42Z", @tz) == ~U[2026-10-01 10:15:00Z]

      future = DateTime.utc_now() |> DateTime.add(1, :day) |> DateTime.to_iso8601()
      assert Periods.parse_anchor(60, future, @tz) == nil
    end

    test "logs a value that is not a date and falls back to the current window" do
      # Module-scoped: the test config mutes logging, and raising the global
      # level would unmute every other test.
      Logger.put_module_level(Periods, :warning)
      on_exit(fn -> Logger.delete_module_level(Periods) end)

      log = capture_log(fn -> assert Periods.parse_anchor(:week, "not-a-date", @tz) == nil end)
      assert log =~ "Ignoring unreadable time_at"
    end
  end

  describe "bounds/4" do
    test "an earlier day is the whole of it, 25 hours on the day summer time ends" do
      assert Periods.bounds(:today, ~D[2026-10-25], @tz, nil) ==
               {~U[2026-10-24 22:00:00Z], ~U[2026-10-25 23:00:00Z]}
    end

    test "a rolling range ends at its anchor" do
      assert Periods.bounds(60, ~U[2026-10-01 10:00:00Z], @tz, nil) ==
               {~U[2026-10-01 09:00:00Z], ~U[2026-10-01 10:00:00Z]}
    end
  end

  describe "step/5" do
    test "a period steps a whole one back, and forward to the current one again" do
      monday = Periods.current_start(:week, @tz)
      last_week = Periods.step(:week, nil, @tz, -1)

      assert last_week == Date.add(monday, -7)
      assert Periods.step(:week, last_week, @tz, 1) == nil
    end

    test "a rolling range steps by its length from now to the minute" do
      now = ~U[2026-10-08 12:34:56Z]
      earlier = Periods.step(60, nil, @tz, -1, now)

      assert earlier == ~U[2026-10-08 11:34:00Z]
      assert Periods.step(60, earlier, @tz, 1, now) == nil
    end
  end

  describe "step_custom/4" do
    test "a whole month steps by a month, not by its days" do
      assert Periods.step_custom("2026-03-01T00:00", "2026-04-01T00:00", @tz, -1) ==
               {"2026-02-01T00:00", "2026-03-01T00:00"}
    end

    test "a whole day steps by a day across a change of the clocks" do
      assert Periods.step_custom("2026-10-25T00:00", "2026-10-26T00:00", @tz, -1) ==
               {"2026-10-24T00:00", "2026-10-25T00:00"}
    end

    test "anything else steps by its own length, and nothing unreadable steps" do
      assert Periods.step_custom("2026-10-08T10:00", "2026-10-08T12:00", @tz, -1) ==
               {"2026-10-08T08:00", "2026-10-08T10:00"}

      assert Periods.step_custom("", "2026-10-08T12:00", @tz, -1) == nil
    end
  end

  describe "step_target/6" do
    test "says where ‹ › go for each kind of range" do
      assert {:anchor, %Date{}} = Periods.step_target(:week, nil, nil, nil, @tz, "-1")
      assert Periods.step_target(:week, nil, nil, nil, @tz, "1") == nil

      assert Periods.step_target(:custom, nil, "2026-10-08T10:00", "2026-10-08T12:00", @tz, "1") ==
               {:dates, "2026-10-08T12:00", "2026-10-08T14:00"}

      assert Periods.step_target(:week, nil, nil, nil, @tz, "2") == nil
    end
  end

  describe "labels/3" do
    test "names a week by its number and days, with the year once it is not this one" do
      assert Periods.labels(:week, ~D[2024-12-30], @tz) == [
               "Week 1 · 30 Dec – 5 Jan 2024",
               "30 Dec – 5 Jan 2024"
             ]
    end

    test "names a rolling window by its ends in the viewer's time, longest first" do
      assert Periods.labels(480, ~U[2026-10-08 08:00:00Z], @tz) == [
               "Thu 8 Oct 02:00 – Thu 8 Oct 10:00",
               "8 Oct 02:00 – 8 Oct 10:00",
               "02:00–10:00"
             ]
    end

    test "has nothing to say about a custom range" do
      assert Periods.labels(:custom, nil, @tz) == []
    end
  end
end
