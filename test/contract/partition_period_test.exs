defmodule AlterneraProxy.Contract.PartitionPeriodTest do
  @moduledoc """
  Contract test for Partition.Period struct.

  Tests:
  - Construction via new/2 for day, week, month
  - from_date/2 for all intervals
  - advance/2 forward and backward
  - name_suffix/1 formatting
  - date_range/1 boundaries
  - expired?/2 retention check
  - compare/2 ordering
  - periods_ahead/2 generation
  - parse_suffix/1 round-trip
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Partition.Period

  describe "new/2 :day" do
    test "creates day period with correct dates" do
      period = Period.new(:day, ~D[2026-03-16])
      assert period.interval == :day
      assert period.start_date == ~D[2026-03-16]
      assert period.end_date == ~D[2026-03-17]
    end
  end

  describe "new/2 :week" do
    test "creates week period from year/week tuple" do
      period = Period.new(:week, {2026, 11})
      assert period.interval == :week
      # Week 11 of 2026 starts on Monday 2026-03-09
      assert period.start_date == ~D[2026-03-09]
      assert period.end_date == ~D[2026-03-16]
    end

    test "handles week 1 (often crosses year boundary)" do
      period = Period.new(:week, {2025, 1})
      assert period.interval == :week
      # ISO week 1 of 2025 starts 2024-12-30
      assert period.start_date == ~D[2024-12-30]
      assert period.end_date == ~D[2025-01-06]
    end
  end

  describe "new/2 :month" do
    test "creates month period with correct dates" do
      period = Period.new(:month, {2026, 3})
      assert period.interval == :month
      assert period.start_date == ~D[2026-03-01]
      assert period.end_date == ~D[2026-04-01]
    end

    test "handles December (end_date crosses year)" do
      period = Period.new(:month, {2026, 12})
      assert period.start_date == ~D[2026-12-01]
      assert period.end_date == ~D[2027-01-01]
    end

    test "handles February in leap year" do
      period = Period.new(:month, {2024, 2})
      assert period.start_date == ~D[2024-02-01]
      assert period.end_date == ~D[2024-03-01]
    end
  end

  describe "from_date/2" do
    test "day returns same date period" do
      period = Period.from_date(:day, ~D[2026-03-16])
      assert period.interval == :day
      assert period.start_date == ~D[2026-03-16]
    end

    test "week returns containing week" do
      # Wednesday March 11, 2026 is in ISO week 11
      period = Period.from_date(:week, ~D[2026-03-11])
      assert period.interval == :week
      assert period.start_date == ~D[2026-03-09]
      assert period.end_date == ~D[2026-03-16]
    end

    test "month returns containing month" do
      period = Period.from_date(:month, ~D[2026-03-16])
      assert period.interval == :month
      assert period.start_date == ~D[2026-03-01]
      assert period.end_date == ~D[2026-04-01]
    end
  end

  describe "advance/2" do
    test "day forward" do
      period = Period.new(:day, ~D[2026-03-16])
      advanced = Period.advance(period, 3)
      assert advanced.start_date == ~D[2026-03-19]
      assert advanced.end_date == ~D[2026-03-20]
    end

    test "day backward" do
      period = Period.new(:day, ~D[2026-03-16])
      advanced = Period.advance(period, -2)
      assert advanced.start_date == ~D[2026-03-14]
    end

    test "week forward" do
      period = Period.new(:week, {2026, 11})
      advanced = Period.advance(period, 2)
      assert advanced.interval == :week
      # Two weeks ahead: week 13
      {year, week} = Period.to_year_week(advanced)
      assert {year, week} == {2026, 13}
    end

    test "week backward across year boundary" do
      period = Period.new(:week, {2026, 2})
      advanced = Period.advance(period, -3)
      assert advanced.interval == :week
      {year, week} = Period.to_year_week(advanced)
      assert year == 2025
      assert week >= 51
    end

    test "month forward" do
      period = Period.new(:month, {2026, 11})
      advanced = Period.advance(period, 3)
      assert advanced.start_date == ~D[2027-02-01]
      assert advanced.end_date == ~D[2027-03-01]
    end

    test "month backward across year boundary" do
      period = Period.new(:month, {2026, 2})
      advanced = Period.advance(period, -3)
      assert advanced.start_date == ~D[2025-11-01]
    end
  end

  describe "name_suffix/1" do
    test "day format" do
      period = Period.new(:day, ~D[2026-03-16])
      assert Period.name_suffix(period) == "d20260316"
    end

    test "week format" do
      period = Period.new(:week, {2026, 11})
      assert Period.name_suffix(period) == "2026w11"
    end

    test "week format with single digit" do
      period = Period.new(:week, {2026, 1})
      assert Period.name_suffix(period) == "2026w01"
    end

    test "month format" do
      period = Period.new(:month, {2026, 3})
      assert Period.name_suffix(period) == "m202603"
    end

    test "month format single digit" do
      period = Period.new(:month, {2026, 1})
      assert Period.name_suffix(period) == "m202601"
    end
  end

  describe "date_range/1" do
    test "returns start and end dates" do
      period = Period.new(:day, ~D[2026-03-16])
      assert Period.date_range(period) == {~D[2026-03-16], ~D[2026-03-17]}
    end

    test "week range is 7 days" do
      period = Period.new(:week, {2026, 11})
      {start, end_date} = Period.date_range(period)
      assert Date.diff(end_date, start) == 7
    end

    test "month range matches calendar month" do
      period = Period.new(:month, {2026, 3})
      {start, end_date} = Period.date_range(period)
      assert start == ~D[2026-03-01]
      assert end_date == ~D[2026-04-01]
      assert Date.diff(end_date, start) == 31
    end
  end

  describe "expired?/2 (weeks, backward compat)" do
    test "period ending before cutoff is expired" do
      old_date = Date.add(Date.utc_today(), -70)
      period = Period.new(:day, old_date)
      assert Period.expired?(period, 4)
    end

    test "current period is not expired" do
      period = Period.current(:day)
      refute Period.expired?(period, 4)
    end
  end

  describe "expired?/3 with interval" do
    test "day interval: 30-day retention" do
      old_period = Period.new(:day, Date.add(Date.utc_today(), -35))
      assert Period.expired?(old_period, 30, :day)

      recent_period = Period.new(:day, Date.add(Date.utc_today(), -5))
      refute Period.expired?(recent_period, 30, :day)
    end

    test "week interval: 4-week retention" do
      old_period = Period.new(:week, {2020, 1})
      assert Period.expired?(old_period, 4, :week)

      current_period = Period.current(:week)
      refute Period.expired?(current_period, 4, :week)
    end

    test "month interval: 3-month retention" do
      today = Date.utc_today()
      old_month = {today.year - 1, today.month}
      old_period = Period.new(:month, old_month)
      assert Period.expired?(old_period, 3, :month)

      current_period = Period.current(:month)
      refute Period.expired?(current_period, 3, :month)
    end

    test "month interval handles year boundary" do
      # 6 months ago from Jan 2026 = Jul 2025
      cutoff = Period.retention_cutoff(6, :month)
      assert cutoff.year <= Date.utc_today().year
    end
  end

  describe "compare/2" do
    test "earlier period is :lt" do
      a = Period.new(:day, ~D[2026-03-15])
      b = Period.new(:day, ~D[2026-03-16])
      assert Period.compare(a, b) == :lt
    end

    test "same period is :eq" do
      a = Period.new(:day, ~D[2026-03-16])
      b = Period.new(:day, ~D[2026-03-16])
      assert Period.compare(a, b) == :eq
    end

    test "later period is :gt" do
      a = Period.new(:day, ~D[2026-03-17])
      b = Period.new(:day, ~D[2026-03-16])
      assert Period.compare(a, b) == :gt
    end

    test "works across intervals" do
      day = Period.new(:day, ~D[2026-03-16])
      week = Period.new(:week, {2026, 11})
      # Week 11 starts 2026-03-09, day is 2026-03-16
      assert Period.compare(day, week) == :gt
    end
  end

  describe "periods_ahead/2" do
    test "returns current + N periods" do
      periods = Period.periods_ahead(:day, 3)
      assert length(periods) == 4

      # All should be day intervals
      assert Enum.all?(periods, &(&1.interval == :day))

      # Should be in order
      dates = Enum.map(periods, & &1.start_date)
      assert dates == Enum.sort(dates, Date)
    end

    test "week periods" do
      periods = Period.periods_ahead(:week, 4)
      assert length(periods) == 5
      assert Enum.all?(periods, &(&1.interval == :week))
    end

    test "month periods" do
      periods = Period.periods_ahead(:month, 2)
      assert length(periods) == 3
      assert Enum.all?(periods, &(&1.interval == :month))
    end
  end

  describe "default_periods_ahead/1" do
    test "day returns 28" do
      assert Period.default_periods_ahead(:day) == 28
    end

    test "week returns 4" do
      assert Period.default_periods_ahead(:week) == 4
    end

    test "month returns 2" do
      assert Period.default_periods_ahead(:month) == 2
    end
  end

  describe "parse_suffix/1" do
    test "parses day suffix" do
      assert {:ok, period} = Period.parse_suffix("d20260316")
      assert period.interval == :day
      assert period.start_date == ~D[2026-03-16]
    end

    test "parses week suffix" do
      assert {:ok, period} = Period.parse_suffix("2026w11")
      assert period.interval == :week
      {year, week} = Period.to_year_week(period)
      assert year == 2026
      assert week == 11
    end

    test "parses month suffix" do
      assert {:ok, period} = Period.parse_suffix("m202603")
      assert period.interval == :month
      assert period.start_date == ~D[2026-03-01]
    end

    test "rejects invalid suffixes" do
      assert :error = Period.parse_suffix("invalid")
      assert :error = Period.parse_suffix("d2026031")
      assert :error = Period.parse_suffix("m20261")
      assert :error = Period.parse_suffix("")
    end

    test "round-trip for day" do
      original = Period.new(:day, ~D[2026-03-16])
      suffix = Period.name_suffix(original)
      {:ok, parsed} = Period.parse_suffix(suffix)
      assert parsed.start_date == original.start_date
      assert parsed.end_date == original.end_date
    end

    test "round-trip for week" do
      original = Period.new(:week, {2026, 11})
      suffix = Period.name_suffix(original)
      {:ok, parsed} = Period.parse_suffix(suffix)
      assert parsed.start_date == original.start_date
      assert parsed.end_date == original.end_date
    end

    test "round-trip for month" do
      original = Period.new(:month, {2026, 3})
      suffix = Period.name_suffix(original)
      {:ok, parsed} = Period.parse_suffix(suffix)
      assert parsed.start_date == original.start_date
      assert parsed.end_date == original.end_date
    end
  end

  describe "to_year_week/1" do
    test "returns {year, week} for week periods" do
      period = Period.new(:week, {2026, 11})
      assert Period.to_year_week(period) == {2026, 11}
    end

    test "returns nil for day periods" do
      period = Period.new(:day, ~D[2026-03-16])
      assert Period.to_year_week(period) == nil
    end

    test "returns nil for month periods" do
      period = Period.new(:month, {2026, 3})
      assert Period.to_year_week(period) == nil
    end
  end
end
