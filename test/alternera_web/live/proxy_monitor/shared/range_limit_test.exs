defmodule AlterneraWeb.ProxyMonitor.Shared.RangeLimitTest do
  @moduledoc """
  Live shows at most 24 hours of an hourly tenant's traffic and 30 days of
  any other's, whatever the URL asks for.
  """

  use ExUnit.Case, async: true

  alias Alternera.Accounts.Tenant
  alias AlterneraWeb.ProxyMonitor.Shared.RangeLimit

  @day 1_440
  @month 43_200

  test "the partition interval decides the limit" do
    assert RangeLimit.for_tenant(%Tenant{partition_interval: :hour}) == @day

    for interval <- [:day, :week, :month, nil] do
      assert RangeLimit.for_tenant(%Tenant{partition_interval: interval}) == @month
    end

    assert RangeLimit.for_tenant(nil) == @month
    assert RangeLimit.for_tenant(%Ash.NotLoaded{}) == @month
  end

  test "which ranges fit" do
    for range <- [1, 60, 1_440, :today, :custom], do: assert(RangeLimit.fits?(range, @day))
    for range <- [1_441, 4_320, :week, :month], do: refute(RangeLimit.fits?(range, @day))
    for range <- [43_200, :today, :week, :month], do: assert(RangeLimit.fits?(range, @month))
  end

  describe "dates/5" do
    test "moves From up and keeps To" do
      assert RangeLimit.dates("2026-11-01T00:00", "2026-11-10T12:30", @day, "UTC") ==
               {"2026-11-09T12:30", "2026-11-10T12:30"}

      assert RangeLimit.dates("2026-01-01T00:00", "2026-03-02T00:00", @month, "UTC") ==
               {"2026-01-31T00:00", "2026-03-02T00:00"}
    end

    test "leaves what fits, runs backwards or does not read" do
      for {from, to} <- [
            {"2026-11-09T12:30", "2026-11-10T12:30"},
            {"2026-11-12T00:00", "2026-11-10T00:00"},
            {"", "2026-11-10T00:00"},
            {"2020-01-01T00:00", ""},
            {nil, nil},
            {"x", "y"}
          ] do
        assert RangeLimit.dates(from, to, @day, "UTC") == {from, to}
      end
    end

    test "a day the clocks change on is one day" do
      zone = "Europe/Stockholm"

      # 25 hours and 23 hours long.
      for {from, to} <- [
            {"2026-10-25T00:00", "2026-10-26T00:00"},
            {"2026-03-29T00:00", "2026-03-30T00:00"}
          ] do
        assert RangeLimit.dates(from, to, @day, zone) == {from, to}
      end

      # 24 hours before lands on a time that was skipped: the clocks' jump.
      assert RangeLimit.dates("2026-03-01T00:00", "2026-03-30T02:30", @day, zone) ==
               {"2026-03-29T03:00", "2026-03-30T02:30"}
    end
  end

  describe "a range that ends in the future" do
    @now ~U[2026-12-31 12:00:30Z]

    test "is counted back from now" do
      window = {~U[2026-12-30 00:00:00Z], ~U[2027-01-05 00:00:00Z]}

      assert RangeLimit.window(window, :custom, @day, "UTC", @now) ==
               {~U[2026-12-30 12:00:30Z], ~U[2027-01-05 00:00:00Z]}

      # Less than the limit of it has been.
      window = {~U[2026-12-31 00:00:00Z], ~U[2027-01-05 00:00:00Z]}
      assert RangeLimit.window(window, :custom, @day, "UTC", @now) == window
      dates = {"2026-12-31T00:00", "2027-01-05T00:00"}
      assert RangeLimit.dates(elem(dates, 0), elem(dates, 1), @day, "UTC", @now) == dates
    end

    test "ends now in its boxes, and stays there as time goes" do
      assert {from, to} =
               RangeLimit.dates("2026-12-30T00:00", "2027-01-05T00:00", @day, "UTC", @now)

      assert {from, to} == {"2026-12-30T12:01", "2026-12-31T12:01"}

      for later <- [0, 20, 40, 3_600] do
        now = DateTime.add(@now, later, :second)
        assert RangeLimit.dates(from, to, @day, "UTC", now) == {from, to}
      end
    end

    test "a link to one says where it starts, by the pause on a paused page" do
      params = %{
        "time_range" => "custom",
        "date_from" => "2026-12-30T00:00",
        "date_to" => "2027-01-05T00:00",
        "paused_at" => @now |> DateTime.to_unix(:millisecond) |> to_string()
      }

      moved = %{params | "date_from" => "2026-12-30T12:01", "date_to" => "2026-12-31T12:01"}
      assert RangeLimit.params(params, @day, "UTC") == {moved, {:from, "2026-12-30T12:01"}}
    end
  end

  describe "a range with one end missing" do
    @now ~U[2026-12-31 12:00:30Z]

    test "goes back no further than the limit" do
      assert RangeLimit.window({~U[2026-10-01 00:00:00Z], nil}, :custom, @day, "UTC", @now) ==
               {~U[2026-12-30 12:00:30Z], nil}

      assert RangeLimit.window({~U[2026-12-31 08:00:00Z], nil}, :custom, @day, "UTC", @now) ==
               {~U[2026-12-31 08:00:00Z], nil}

      assert RangeLimit.window({nil, ~U[2026-10-01 00:00:00Z]}, :custom, @day, "UTC", @now) ==
               {~U[2026-09-30 00:00:00Z], ~U[2026-10-01 00:00:00Z]}

      assert RangeLimit.window({nil, nil}, :custom, @day, "UTC", @now) == {nil, nil}
    end

    test "opens a tab with the missing To now and From within the limit" do
      assert {from, to} = RangeLimit.default_dates("2026-10-01T00:00", "", @day, "UTC")
      width = NaiveDateTime.diff(naive(to), naive(from), :minute)
      assert width == @day
    end

    defp naive(minute), do: NaiveDateTime.from_iso8601!(minute <> ":00")
  end

  describe "params/3" do
    test "a preset that is too long becomes the longest one" do
      assert RangeLimit.params(%{"time_range" => "10080", "url" => "x"}, @day, "UTC") ==
               {%{"time_range" => "1440", "url" => "x"}, {:range, @day}}

      assert RangeLimit.params(%{"time_range" => "week"}, @day, "UTC") ==
               {%{"time_range" => "1440"}, {:range, @day}}
    end

    test "an earlier window keeps its end" do
      at = "2026-02-03T10:00:00Z"

      assert {%{"time_range" => "1440", "time_at" => ^at}, {:range, @day}} =
               RangeLimit.params(%{"time_range" => "10080", "time_at" => at}, @day, "UTC")

      # The week of Monday 2 February ends as the 9th begins.
      assert {%{"time_range" => "1440", "time_at" => "2026-02-09T00:00:00Z"}, {:range, @day}} =
               RangeLimit.params(
                 %{"time_range" => "week", "time_at" => "2026-02-02"},
                 @day,
                 "UTC"
               )
    end

    test "a custom range says where From went" do
      params = %{
        "time_range" => "custom",
        "date_from" => "2026-02-01T00:00",
        "date_to" => "2026-02-05T08:00"
      }

      assert RangeLimit.params(params, @day, "UTC") ==
               {%{params | "date_from" => "2026-02-04T08:00"}, {:from, "2026-02-04T08:00"}}

      assert RangeLimit.params(params, @month, "UTC") == {params, nil}
    end

    test "what fits, or is not there, is left alone" do
      for params <- [%{}, %{"time_range" => "60"}, %{"time_range" => "today"}] do
        assert RangeLimit.params(params, @day, "UTC") == {params, nil}
      end
    end
  end

  test "the limit in words" do
    assert RangeLimit.label(@day) == "24 hours"
    assert RangeLimit.label(@month) == "30 days"
  end
end
