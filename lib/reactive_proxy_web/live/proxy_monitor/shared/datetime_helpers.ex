defmodule ReactiveProxyWeb.ProxyMonitor.Shared.DatetimeHelpers do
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

  alias ReactiveProxy.Partition.UUIDv7
  alias ReactiveProxyWeb.Live.Shared.FrozenWindow

  # Parse time_range from URL params, with default fallback
  def parse_time_range("custom", _default), do: :custom
  def parse_time_range(nil, default), do: default
  def parse_time_range("", default), do: default

  def parse_time_range(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {num, ""} when num > 0 -> num
      _ -> default
    end
  end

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

  `time_range` is either a positive number of minutes or `:custom`, in which
  case `date_from`/`date_to` are the raw `datetime-local` strings and are read
  in `timezone`. A custom range that does not parse, or is missing an end,
  falls back to `default_minutes` rather than to an unbounded scan.

  Both ends are pinned to `paused_at` while frozen, so the window stops
  sliding and rows recorded after the pause stay out of a reloaded view.
  """
  def window(time_range, date_from, date_to, timezone, paused_at \\ nil, default_minutes \\ 60)

  def window(:custom, date_from, date_to, timezone, paused_at, default_minutes) do
    zone = timezone || "UTC"

    case {parse_datetime(date_from, zone), parse_datetime(date_to, zone)} do
      {%DateTime{} = from, %DateTime{} = to} ->
        FrozenWindow.cap_range({from, to}, paused_at)

      _ ->
        FrozenWindow.relative_range(default_minutes, paused_at)
    end
  end

  def window(minutes, _date_from, _date_to, _timezone, paused_at, _default_minutes)
      when is_integer(minutes) and minutes > 0 do
    FrozenWindow.relative_range(minutes, paused_at)
  end

  def window(_time_range, _date_from, _date_to, _timezone, paused_at, default_minutes) do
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
end
