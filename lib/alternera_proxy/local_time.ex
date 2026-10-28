defmodule AlterneraProxy.LocalTime do
  @moduledoc """
  Days, weeks and months as a viewer has them: in their own timezone, a week
  starting on Monday. Every time range's Today, This week and This month, and
  the earlier ones its ‹ › step back to, come from here, so they agree on
  where one begins — including on the days the clocks change, which are 23 or
  25 hours long.

  Units are `:day`, `:week` and `:month`. Times go in and come out in UTC.
  """

  @units [:day, :week, :month]

  def units, do: @units

  @doc "The viewer's date at `datetime`."
  def to_date(%DateTime{} = datetime, timezone),
    do: datetime |> DateTime.shift_zone!(timezone) |> DateTime.to_date()

  @doc "The viewer's current date."
  def today(timezone, now \\ DateTime.utc_now()), do: to_date(now, timezone)

  @doc """
  Midnight in `timezone` of a date, or of the day `datetime` falls in, in UTC.
  A midnight the clocks skip starts the day when they resume.
  """
  def day_start(%DateTime{} = datetime, timezone),
    do: datetime |> to_date(timezone) |> day_start(timezone)

  def day_start(%Date{} = date, timezone) do
    case DateTime.new(date, ~T[00:00:00], timezone) do
      {:ok, midnight} -> midnight
      {:ambiguous, first, _second} -> first
      {:gap, _before, resumed} -> resumed
    end
    |> DateTime.shift_zone!("Etc/UTC")
  end

  @doc "The first day of the `unit` holding `date`."
  def first_day(:day, date), do: date
  def first_day(:week, date), do: Date.beginning_of_week(date, :monday)
  def first_day(:month, date), do: Date.beginning_of_month(date)

  @doc "The first day of the `unit` `steps` units after the one starting on `first`."
  def shift(:day, first, steps), do: Date.add(first, steps)
  def shift(:week, first, steps), do: Date.add(first, 7 * steps)
  def shift(:month, first, steps), do: Date.shift(first, month: steps)

  @doc "Where the `unit` holding `datetime` starts, in UTC."
  def start_of(unit, %DateTime{} = datetime, timezone) do
    unit |> first_day(to_date(datetime, timezone)) |> day_start(timezone)
  end

  @doc """
  The start of every `unit` from the one holding `from` up to `to`, in UTC:
  before `to`, or up to and including it with `inclusive: true`.
  """
  def starts(unit, %DateTime{} = from, %DateTime{} = to, timezone, opts \\ []) do
    keep = if opts[:inclusive], do: [:lt, :eq], else: [:lt]

    unit
    |> first_day(to_date(from, timezone))
    |> Stream.iterate(&shift(unit, &1, 1))
    |> Stream.map(&day_start(&1, timezone))
    |> Enum.take_while(&(DateTime.compare(&1, to) in keep))
  end
end
