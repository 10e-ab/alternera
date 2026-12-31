defmodule AlterneraWeb.ProxyMonitor.Shared.RangeLimit do
  @moduledoc """
  How much time Live shows at once: 24 hours for a tenant with hourly
  partitions, 30 days for every other.

  The planner opens and locks every partition a time range covers, whatever
  the row cap (`ScanCap`) then leaves of it, so a month of hourly partitions
  is some 720 of them for each query of a page that keeps re-reading. The
  limit is on the width alone: a custom range or a step of ‹ › goes as far
  back as the tenant's retention. Search has no such limit, because it reads
  a wide range in chunks.

  `ProxyMonitorLive` limits the URL's range (`params/3`), which every tab
  takes its own from, and says so in a notice. A tab reads before the URL
  has come round, so each also limits the window it is about to query
  (`range/2`, `window/5`).

  Connections and WebSocket Sessions also list what was opened before the
  range and is still open, so their queries read every partition whatever the
  limit; it bounds what they list there, not what they open.

  The width of a custom range is counted on the viewer's clock, so a day
  the clocks go back on is still one day.
  """

  alias Alternera.Accounts.Tenant
  alias AlterneraWeb.Live.Shared.FrozenWindow
  alias AlterneraWeb.Periods
  alias AlterneraWeb.ProxyMonitor.FilterHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.DatetimeHelpers

  @hourly_minutes 1_440
  @default_minutes Periods.max_minutes()

  @doc "The widest range for a tenant, in minutes, by the partition interval in force."
  @spec for_tenant(Tenant.t() | term()) :: pos_integer()
  def for_tenant(%Tenant{} = tenant) do
    case Tenant.effective_partition_interval(tenant) do
      :hour -> @hourly_minutes
      _day_week_or_month -> @default_minutes
    end
  end

  # No tenant chosen, or one that did not load: there is nothing to query.
  def for_tenant(_none), do: @default_minutes

  @doc "The limit of an installation with no shorter one: 30 days."
  def default_minutes, do: @default_minutes

  @doc """
  Whether a range fits the limit. A calendar period is judged by its whole
  length, not by how much of it has passed; This month fits 30 days in a
  month of 31 too, and Today fits 24 hours on a day of 25.
  """
  def fits?(minutes, limit) when is_integer(minutes), do: minutes <= limit
  def fits?(:week, limit), do: limit >= 7 * 1_440
  def fits?(:month, limit), do: limit >= 30 * 1_440
  def fits?(_today_custom_or_none, _limit), do: true

  @doc "The range itself when it fits, else the last `limit` minutes."
  def range(range, limit), do: if(fits?(range, limit), do: range, else: limit)

  @doc """
  A custom range's window no wider than the limit, its end kept; the other
  ranges are limited by `range/2`.

  The limit is counted back from the end, or from now (the pause, when
  `paused_at` is given) for a window that ends later: nothing is recorded
  there yet. A missing end is now, and a missing start the limit before the
  end. With neither there is nothing to go by, and the caller has a default.
  """
  def window(window, range, limit, timezone, paused_at \\ nil)

  def window({nil, nil} = window, :custom, _limit, _timezone, _paused_at), do: window

  def window({from, to} = window, :custom, limit, timezone, paused_at) do
    now = FrozenWindow.now(paused_at)
    earliest = before(Enum.min([to || now, now], DateTime), limit, timezone || "Etc/UTC")

    if from && not DateTime.before?(from, earliest), do: window, else: {earliest, to}
  end

  def window(window, _range, _limit, _timezone, _paused_at), do: window

  @doc """
  A custom range's From and To as their boxes hold them, From moved up when
  they are further apart than the limit. A To in the future then becomes now,
  so that From does not creep on with the clock. Dates that do not read, and
  a range with one of them missing, stay: its box says that it is required.
  """
  def dates(date_from, date_to, limit, timezone, paused_at \\ nil) do
    zone = timezone || "Etc/UTC"

    with {%DateTime{}, %DateTime{} = to} = window <-
           DatetimeHelpers.calculate_date_range(:custom, date_from, date_to, zone),
         {from, ^to} when {from, to} != window <- window(window, :custom, limit, zone, paused_at) do
      now = FrozenWindow.now(paused_at)

      if DateTime.after?(to, now) do
        to = whole_minute(now)
        {boxed(before(to, limit, zone), zone), boxed(to, zone)}
      else
        {boxed(from, zone), date_to}
      end
    else
      _fits_or_does_not_read -> {date_from, date_to}
    end
  end

  @doc """
  The From and To a tab opens with: a missing one gets its default
  (`FilterHelpers.default_custom_date_range/3`), and the two are limited.
  """
  def default_dates(date_from, date_to, limit, timezone, paused_at \\ nil) do
    {date_from, date_to} =
      FilterHelpers.default_custom_date_range(date_from, date_to, timezone)

    dates(date_from, date_to, limit || @default_minutes, timezone, paused_at)
  end

  @doc """
  The URL's parameters with their time range limited, and what was done:
  `nil`, `{:range, minutes}` for a preset cut to its last `minutes`, or
  `{:from, date_from}` for a custom range whose From was moved. A paused
  page's `paused_at` is read from the parameters unless it is given.
  """
  def params(params, limit, timezone, paused_at \\ nil) do
    case range_param(params["time_range"]) do
      :custom -> limit_dates(params, limit, timezone, paused_at || FrozenWindow.parse(params))
      range -> limit_range(params, range, limit, timezone)
    end
  end

  defp range_param(value) when is_binary(value), do: Periods.range_value(value)
  defp range_param(_missing), do: nil

  defp limit_dates(params, limit, timezone, paused_at) do
    date_from = params["date_from"]

    case dates(date_from, params["date_to"], limit, timezone, paused_at) do
      {^date_from, _to} -> {params, nil}
      {moved, to} -> {Map.merge(params, %{"date_from" => moved, "date_to" => to}), {:from, moved}}
    end
  end

  defp limit_range(params, range, limit, timezone) do
    if fits?(range, limit) do
      {params, nil}
    else
      params =
        params
        |> keep_end(range, timezone)
        |> Map.put("time_range", to_string(limit))

      {params, {:range, limit}}
    end
  end

  # A rolling range's `time_at` is its end already; an earlier week's or
  # month's is the date it starts on, so its end takes the place of that.
  defp keep_end(params, range, timezone) when is_atom(range) do
    case Periods.anchor(range, params["time_at"], timezone) do
      nil ->
        Map.delete(params, "time_at")

      anchor ->
        {_from, to} = Periods.bounds(range, anchor, timezone, nil)
        Map.put(params, "time_at", Periods.to_param(to))
    end
  end

  defp keep_end(params, _minutes, _timezone), do: params

  @doc ~s(The limit in words: "24 hours", "30 days".)
  def label(limit) when limit <= 2_880, do: "#{div(limit, 60)} hours"
  def label(limit), do: "#{div(limit, 1_440)} days"

  # The limit before an instant, on the viewer's clock.
  defp before(at, limit, zone) do
    at
    |> DateTime.shift_zone!(zone)
    |> DateTime.to_naive()
    |> NaiveDateTime.add(-limit, :minute)
    |> instant(zone)
  end

  # Up, so that the minute that is passing is inside.
  defp whole_minute(at),
    do: at |> DateTime.add(1, :minute) |> Map.merge(%{second: 0, microsecond: {0, 0}})

  defp boxed(at, zone), do: FilterHelpers.format_datetime_local(at, zone)

  # As `DatetimeHelpers.parse_datetime/2` reads a time a clock change repeats
  # or skips.
  defp instant(naive, zone) do
    at =
      case DateTime.from_naive(naive, zone) do
        {:ok, at} -> at
        {:ambiguous, first, _second} -> first
        {:gap, _before, after_gap} -> after_gap
      end

    DateTime.shift_zone!(at, "Etc/UTC")
  end
end
