defmodule AlterneraProxyWeb.ProxyMonitor.Shared.DatetimeHelpers do
  @moduledoc """
  Shared datetime parsing and calculation helpers for ProxyMonitor tabs.

  `window/6` is the one place a time-range control becomes an actual window.
  Four tabs used to work this out for themselves, and three of the four got
  it wrong the same way: they parsed with `DateTime.from_iso8601/1`, which
  demands a UTC offset that a `datetime-local` control never sends, so the
  parse always failed and a custom range silently became a fixed recent
  lookback. They also reduced the range to a DURATION and re-anchored it at
  now, which loses where the user put it even when the parse works.
  """

  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxyWeb.Live.Shared.FrozenWindow
  alias AlterneraProxyWeb.Periods

  # Parse time_range from URL params, with default fallback. Today, This week
  # and This month are atoms — see `AlterneraProxyWeb.Periods`.
  def parse_time_range("custom", _default), do: :custom
  def parse_time_range("today", _default), do: :today
  def parse_time_range("week", _default), do: :week
  def parse_time_range("month", _default), do: :month
  def parse_time_range(nil, default), do: default
  def parse_time_range("", default), do: default

  def parse_time_range(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {num, ""} when num > 0 -> min(num, Periods.max_minutes())
      _ -> default
    end
  end

  @doc """
  A custom range's date as the parent sent it with the range, or the one the
  tab already has when it sent none. `""` is none too: the parent's own dates
  are empty until a custom range has been chosen on it.
  """
  def sent_or_kept(sent, _kept) when sent not in [nil, ""], do: sent
  def sent_or_kept(_sent, kept), do: kept

  # Calculate date range based on time_range value and custom dates
  # Returns {from_date, to_date} tuple
  def calculate_date_range(:custom, date_from, date_to, timezone) do
    from_date = parse_datetime(date_from, timezone)
    to_date = parse_datetime(date_to, timezone)
    {from_date, to_date}
  end

  def calculate_date_range(time_range_minutes, _date_from, _date_to, _timezone)
      when is_integer(time_range_minutes) do
    # The clock ids are minted from, since the range becomes id bounds.
    now = UUIDv7.now()
    from_date = DateTime.add(now, -time_range_minutes, :minute)
    {from_date, now}
  end

  def calculate_date_range(period, _date_from, _date_to, timezone)
      when period in [:today, :week, :month] do
    Periods.bounds(period, nil, timezone, UUIDv7.now())
  end

  def calculate_date_range(_, _, _, _), do: {nil, nil}

  # Parse datetime string from HTML datetime-local input
  # Supports both formats: "YYYY-MM-DDTHH:MM" and "YYYY-MM-DDTHH:MM:SS"
  def parse_datetime("", _timezone), do: nil
  def parse_datetime(nil, _timezone), do: nil

  def parse_datetime(datetime_str, timezone) do
    # Try parsing with seconds first, then without
    naive_result =
      case NaiveDateTime.from_iso8601(datetime_str) do
        {:ok, _} = result -> result
        _ -> NaiveDateTime.from_iso8601(datetime_str <> ":00")
      end

    case naive_result do
      {:ok, naive_dt} ->
        # Convert from local timezone to UTC. A wall-clock time a DST change
        # repeats takes its first occurrence; one a DST change skips takes
        # the instant the clocks jump to.
        case DateTime.from_naive(naive_dt, timezone) do
          {:ok, dt} -> DateTime.shift_zone!(dt, "Etc/UTC")
          {:ambiguous, dt, _} -> DateTime.shift_zone!(dt, "Etc/UTC")
          {:gap, _, dt} -> DateTime.shift_zone!(dt, "Etc/UTC")
          {:error, _} -> nil
        end

      _ ->
        nil
    end
  end

  @doc """
  The absolute `{from, to}` window a time-range control selects.

  `time_range` is a positive number of minutes, `:today`/`:week`/`:month`,
  or `:custom`, in which case `date_from`/`date_to` are the raw
  `datetime-local` strings and are read in `timezone`. A custom range that
  does not parse, or is missing an end, falls back to `default_minutes`
  rather than to an unbounded scan.

  `anchor` is an earlier window the range's ‹ › stepped back to (see
  `AlterneraProxyWeb.Periods`): that window whole, rather than one ending now.

  Both ends are pinned to `paused_at` while frozen, so the window stops
  sliding and rows recorded after the pause stay out of a reloaded view.
  """
  def window(
        time_range,
        date_from,
        date_to,
        timezone,
        paused_at \\ nil,
        default_minutes \\ 60,
        anchor \\ nil
      )

  def window(:custom, date_from, date_to, timezone, paused_at, default_minutes, _anchor) do
    zone = timezone || "UTC"

    case {parse_datetime(date_from, zone), parse_datetime(date_to, zone)} do
      {%DateTime{} = from, %DateTime{} = to} ->
        FrozenWindow.cap_range({from, to}, paused_at)

      _ ->
        FrozenWindow.relative_range(default_minutes, paused_at)
    end
  end

  def window(range, _date_from, _date_to, timezone, paused_at, _default_minutes, anchor)
      when anchor != nil do
    range
    |> Periods.bounds(anchor, timezone, FrozenWindow.now(paused_at))
    |> FrozenWindow.cap_range(paused_at)
  end

  def window(period, _date_from, _date_to, timezone, paused_at, _default_minutes, nil)
      when period in [:today, :week, :month] do
    Periods.bounds(period, nil, timezone, FrozenWindow.now(paused_at))
  end

  def window(minutes, _date_from, _date_to, _timezone, paused_at, _default_minutes, nil)
      when is_integer(minutes) and minutes > 0 do
    FrozenWindow.relative_range(minutes, paused_at)
  end

  def window(_time_range, _date_from, _date_to, _timezone, paused_at, default_minutes, _anchor) do
    FrozenWindow.relative_range(default_minutes, paused_at)
  end

  @doc """
  A window as UUIDv7 id bounds.

  Recorded rows carry a UUIDv7 primary key, so a window expressed as ids
  rides the `(tenant_id, id)` index instead of a timestamp column. A live row
  has to be judged against the same bounds the reload applies, or the two
  disagree.
  """
  def id_bounds({from, to}) do
    {from && UUIDv7.from_datetime(from), to && UUIDv7.upper_bound(to)}
  end

  def id_bounds(nil), do: {nil, nil}

  @doc """
  Whether `id` sits inside `bounds` from `id_bounds/1`.

  Compares the canonical lowercase hex forms as binaries, which orders them
  the way Postgres orders the uuid column.
  """
  def within_id_bounds?(_id, {nil, nil}), do: true

  def within_id_bounds?(id, {from_id, to_id}) do
    id = id |> to_string() |> String.downcase()

    (is_nil(from_id) or id >= from_id) and (is_nil(to_id) or id <= to_id)
  end

  # Helper to calculate time range in minutes from socket assigns
  # Extracted to reduce cyclomatic complexity in handle_params
  def get_time_range_minutes(time_range, date_from, date_to, timezone, default \\ 5)

  def get_time_range_minutes(:custom, date_from, date_to, timezone, default) do
    {from, to} = calculate_date_range(:custom, date_from, date_to, timezone || "UTC")
    if from && to, do: DateTime.diff(to, from, :minute), else: default
  end

  def get_time_range_minutes(time_range, _date_from, _date_to, _timezone, _default)
      when is_integer(time_range),
      do: time_range

  # A period so far: from its start to now.
  def get_time_range_minutes(period, _date_from, _date_to, timezone, _default)
      when period in [:today, :week, :month] do
    {from, to} = calculate_date_range(period, nil, nil, timezone || "UTC")
    max(DateTime.diff(to, from, :minute), 1)
  end
end
