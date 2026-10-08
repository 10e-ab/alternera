defmodule ReactiveProxyWeb.Periods do
  @moduledoc """
  Today, This week and This month in a time range, and where its ‹ › go.

  A calendar period steps to the one before or after; a rolling range — Last
  24 hours — to the stretch as long before or after it. Either way the window
  on show is kept as an *anchor*, `nil` while it is the current one:

    * a calendar period's first day, a `Date`
    * a rolling range's end, a `DateTime` to the minute

  so a link to it means the same window tomorrow, and the select names it
  ("28 Sep – 4 Oct") rather than the range turning into a custom one with
  date boxes to read. A custom range steps by its own length, or by a whole
  day, week or month when it covers exactly one.

  Days, weeks (from Monday) and months are the viewer's, from
  `ReactiveProxy.LocalTime`. Every instant is UTC.
  """

  require Logger

  alias ReactiveProxy.LocalTime
  alias ReactiveProxyWeb.ProxyMonitor.Shared.DatetimeHelpers

  @periods [:today, :week, :month]

  # The longest rolling range, Last 30 days. A longer one only reaches the
  # server in a hand-written URL or event, and would scan everything.
  @max_minutes 43_200

  def periods, do: @periods

  @doc "The most minutes a rolling range covers; more is read as this."
  def max_minutes, do: @max_minutes

  @doc "Whether a range value is a calendar period."
  def period?(range), do: range in @periods

  @doc "Whether ‹ › step a range by anchor: a calendar period or a rolling range."
  def anchored?(range), do: period?(range) or (is_integer(range) and range > 0)

  @doc "The first day of the current `period`."
  def current_start(period, timezone),
    do: LocalTime.first_day(unit(period), LocalTime.today(zone(timezone)))

  @doc """
  Where a range that ends now starts: the viewer's midnight for `:today`,
  that of Monday for `:week` and of the first for `:month`, else `minutes`
  before `now`.
  """
  def range_from(:today, timezone, now), do: LocalTime.day_start(now, zone(timezone))

  def range_from(period, timezone, now) when period in [:week, :month],
    do: LocalTime.start_of(period, now, zone(timezone))

  def range_from(minutes, _timezone, now) when is_integer(minutes),
    do: DateTime.add(now, -minutes, :minute)

  @doc """
  The anchor a URL value names, or `nil` for the current window — which is
  also what a value in or past it comes to, and anything unreadable.
  """
  def parse_anchor(period, value, timezone) when period in @periods and value not in [nil, ""] do
    with {:ok, date} <- Date.from_iso8601(value),
         first = LocalTime.first_day(unit(period), date),
         :lt <- Date.compare(first, current_start(period, timezone)) do
      first
    else
      {:error, reason} -> unreadable_anchor(value, reason)
      _current_or_later -> nil
    end
  end

  # A rolling range's end, while it is before now.
  def parse_anchor(minutes, value, _timezone)
      when is_integer(minutes) and is_binary(value) and value != "" do
    with {:ok, at, _offset} <- DateTime.from_iso8601(value),
         at = to_minute(at),
         :lt <- DateTime.compare(at, DateTime.utc_now()) do
      at
    else
      {:error, reason} -> unreadable_anchor(value, reason)
      _now_or_later -> nil
    end
  end

  def parse_anchor(_range, _value, _timezone), do: nil

  @doc """
  A range as the forms and URLs carry it — "60", "today", "custom" — as the
  functions here take it. `nil` for anything else.
  """
  def range_value(range) when is_binary(range) do
    case range do
      "custom" ->
        :custom

      period when period in ["today", "week", "month"] ->
        String.to_existing_atom(period)

      minutes ->
        with(
          {n, ""} when n > 0 <- Integer.parse(minutes),
          do: min(n, @max_minutes),
          else: (_ -> nil)
        )
    end
  end

  def range_value(range), do: range

  @doc "`parse_anchor/3` for a range and an anchor as a form or URL carries them."
  def anchor(range, value, timezone), do: parse_anchor(range_value(range), value, timezone)

  # A `time_at` that is not a date — a hand-edited or truncated link. It
  # falls back to the current window, which the link did not mean.
  defp unreadable_anchor(value, reason) do
    Logger.warning(
      "[Periods] Ignoring unreadable time_at #{inspect(String.slice(value, 0, 64))}: #{inspect(reason)}"
    )

    nil
  end

  @doc """
  Where one step of ‹ › goes from the window on show: `{:anchor, anchor}`
  for a period or rolling range (`nil` once back on the current window),
  `{:dates, date_from, date_to}` for a custom range, or `nil` when there is
  nowhere to go — › on the current window, or a custom range that does not
  read. `dir` is the button's "-1" or "1".
  """
  def step_target(range, anchor, date_from, date_to, timezone, dir) when dir in ["-1", "1"] do
    steps = String.to_integer(dir)

    cond do
      steps > 0 and not forward?(range, anchor, date_from, date_to, timezone) ->
        nil

      anchored?(range) ->
        {:anchor, step(range, anchor, timezone, steps)}

      range == :custom ->
        case step_custom(date_from, date_to, timezone, steps) do
          {from, to} -> {:dates, from, to}
          nil -> nil
        end

      true ->
        nil
    end
  end

  def step_target(_range, _anchor, _date_from, _date_to, _timezone, _dir), do: nil

  @doc "An anchor as it travels in the URL."
  def to_param(nil), do: nil
  def to_param(%Date{} = date), do: Date.to_iso8601(date)
  def to_param(%DateTime{} = at), do: DateTime.to_iso8601(at)

  @doc """
  `{from, to}` for a range that is not custom: an earlier window whole, else
  from where the range starts up to `now` — the caller's own, so a paused
  view passes its pause instant.
  """
  def bounds(period, %Date{} = anchor, timezone, _now) when period in @periods do
    next = LocalTime.shift(unit(period), anchor, 1)
    {LocalTime.day_start(anchor, zone(timezone)), LocalTime.day_start(next, zone(timezone))}
  end

  def bounds(minutes, %DateTime{} = at, _timezone, _now) when is_integer(minutes),
    do: {DateTime.add(at, -minutes, :minute), at}

  def bounds(range, _anchor, timezone, now), do: {range_from(range, timezone, now), now}

  @doc """
  The anchor one step of ‹ › lands on: the window `steps` before or after the
  one on show, `nil` once that is the current one.
  """
  def step(range, anchor, timezone, steps, now \\ DateTime.utc_now())

  def step(period, anchor, timezone, steps, _now) when period in @periods do
    current = current_start(period, timezone)
    first = LocalTime.shift(unit(period), anchor || current, steps)
    if Date.compare(first, current) == :lt, do: first
  end

  # From now to the minute, so the windows a range steps through line up.
  def step(minutes, anchor, _timezone, steps, now) when is_integer(minutes) do
    current = to_minute(now)
    at = DateTime.add(anchor || current, steps * minutes, :minute)
    if DateTime.compare(at, current) == :lt, do: at
  end

  @doc """
  Where one step of a custom range lands, as the `{date_from, date_to}`
  strings its From and To boxes take — To being the end itself. A whole day,
  week or month steps by one; anything else by its own length. `nil` when a
  date is missing or unreadable.
  """
  def step_custom(date_from, date_to, timezone, steps) do
    tz = zone(timezone)

    with {from, to} <- custom_window(date_from, date_to, tz) do
      {from, to} =
        case calendar_unit(from, to, tz) do
          nil ->
            shift = steps * DateTime.diff(to, from)
            {DateTime.add(from, shift), DateTime.add(to, shift)}

          unit ->
            first = LocalTime.shift(unit, LocalTime.to_date(from, tz), steps)
            next = LocalTime.shift(unit, first, 1)
            {LocalTime.day_start(first, tz), LocalTime.day_start(next, tz)}
        end

      {local(from, tz), local(to, tz)}
    end
  end

  @doc """
  Whether › has anywhere to go: back from an earlier window, or along a
  custom range that ends before now.
  """
  def forward?(range, anchor, date_from, date_to, timezone)

  def forward?(_range, anchor, _date_from, _date_to, _timezone) when anchor != nil, do: true

  def forward?(:custom, nil, date_from, date_to, timezone) do
    case custom_window(date_from, date_to, zone(timezone)) do
      {_from, to} -> DateTime.compare(to, DateTime.utc_now()) == :lt
      nil -> false
    end
  end

  def forward?(_range, nil, _date_from, _date_to, _timezone), do: false

  @doc """
  Every way to name the window on show, longest first: the `FitPeriodLabel`
  hook shows the longest one the select has room for. The weekday and the
  week number are what goes first.
  """
  def labels(range, anchor, timezone) when range in @periods do
    first = anchor || current_start(range, timezone)
    year = year_suffix(first, timezone)

    case range do
      :today ->
        [
          Calendar.strftime(first, "%A %-d %B") <> year,
          Calendar.strftime(first, "%a %-d %b") <> year,
          Calendar.strftime(first, "%-d %b") <> year
        ]

      :week ->
        {_year, week} = :calendar.iso_week_number(Date.to_erl(first))
        ["Week #{week} · #{week_days(first)}#{year}", week_days(first) <> year]

      :month ->
        [Calendar.strftime(first, "%B %Y"), Calendar.strftime(first, "%b %Y")]
    end
  end

  def labels(minutes, %DateTime{} = at, timezone) when is_integer(minutes) do
    {from, to} = local_window(minutes, at, timezone)

    [
      "#{Calendar.strftime(from, "%a %-d %b %H:%M")} – #{Calendar.strftime(to, "%a %-d %b %H:%M")}",
      "#{Calendar.strftime(from, "%-d %b %H:%M")} – #{Calendar.strftime(to, "%-d %b %H:%M")}",
      short_window(minutes, from, to)
    ]
  end

  def labels(_range, _anchor, _timezone), do: []

  defp short_window(minutes, from, to) do
    cond do
      minutes < 1440 -> "#{Calendar.strftime(from, "%H:%M")}–#{Calendar.strftime(to, "%H:%M")}"
      from.month == to.month -> "#{from.day}–#{Calendar.strftime(to, "%-d %b")}"
      true -> "#{Calendar.strftime(from, "%-d %b")} – #{Calendar.strftime(to, "%-d %b")}"
    end
  end

  defp custom_window(date_from, date_to, tz) do
    with %DateTime{} = from <- DatetimeHelpers.parse_datetime(date_from, tz),
         %DateTime{} = to <- DatetimeHelpers.parse_datetime(date_to, tz),
         :lt <- DateTime.compare(from, to) do
      {from, to}
    else
      _ -> nil
    end
  end

  # A custom range that is exactly one month, week or day — what a step from
  # one lands on — keeps stepping by it.
  defp calendar_unit(from, to, tz) do
    Enum.find([:month, :week, :day], fn unit ->
      first = LocalTime.to_date(from, tz)

      from == LocalTime.start_of(unit, from, tz) and
        to == LocalTime.day_start(LocalTime.shift(unit, LocalTime.first_day(unit, first), 1), tz)
    end)
  end

  defp local(at, tz), do: at |> DateTime.shift_zone!(tz) |> Calendar.strftime("%Y-%m-%dT%H:%M")

  defp local_window(minutes, at, timezone) do
    {at |> DateTime.add(-minutes, :minute) |> DateTime.shift_zone!(zone(timezone)),
     DateTime.shift_zone!(at, zone(timezone))}
  end

  defp to_minute(%DateTime{} = at), do: at |> Map.put(:second, 0) |> DateTime.truncate(:second)

  defp unit(:today), do: :day
  defp unit(period) when period in [:week, :month], do: period

  defp zone(nil), do: "Etc/UTC"
  defp zone(timezone), do: timezone

  defp week_days(first) do
    last = Date.add(first, 6)

    if first.month == last.month,
      do: "#{first.day}–#{Calendar.strftime(last, "%-d %b")}",
      else: "#{Calendar.strftime(first, "%-d %b")} – #{Calendar.strftime(last, "%-d %b")}"
  end

  # The viewer's year, not UTC's: in Stockholm the year turns an hour or two
  # before it does there.
  defp year_suffix(date, timezone),
    do: if(date.year == LocalTime.today(zone(timezone)).year, do: "", else: " #{date.year}")
end
