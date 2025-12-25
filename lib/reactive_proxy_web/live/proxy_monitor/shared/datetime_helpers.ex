defmodule ReactiveProxyWeb.ProxyMonitor.Shared.DatetimeHelpers do
  @moduledoc """
  Shared datetime parsing and calculation helpers for ProxyMonitor tabs.
  """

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
    now = DateTime.utc_now()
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
        # Convert from local timezone to UTC
        case DateTime.from_naive(naive_dt, timezone) do
          {:ok, dt} -> DateTime.shift_zone!(dt, "Etc/UTC")
          _ -> nil
        end

      _ ->
        nil
    end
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
