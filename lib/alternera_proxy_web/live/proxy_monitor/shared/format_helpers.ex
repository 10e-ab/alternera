defmodule AlterneraProxyWeb.ProxyMonitor.Shared.FormatHelpers do
  @moduledoc """
  Shared formatting helper functions for proxy monitor components.
  """

  require Logger

  @doc """
  Formats a duration for a WebSocket session based on connected_at and disconnected_at timestamps.
  """
  def format_duration(%{connected_at: connected_at, disconnected_at: nil})
      when is_struct(connected_at, DateTime) do
    diff_seconds = DateTime.diff(DateTime.utc_now(), connected_at, :second)
    format_duration_seconds(diff_seconds)
  end

  def format_duration(%{connected_at: connected_at, disconnected_at: disconnected_at})
      when is_struct(connected_at, DateTime) and is_struct(disconnected_at, DateTime) do
    diff_seconds = DateTime.diff(disconnected_at, connected_at, :second)
    format_duration_seconds(diff_seconds)
  end

  def format_duration(_), do: "-"

  @doc """
  The time between two `DateTime`s, as `42s`, `3m 7s` or `2h 15m`.
  No start renders `—`; a start with no finish renders `Running...`
  (an Observatory run still in progress).
  """
  def format_duration(nil, _finished_at), do: "—"
  def format_duration(_started_at, nil), do: "Running..."

  def format_duration(started_at, finished_at) do
    finished_at
    |> DateTime.diff(started_at, :second)
    |> format_duration_seconds()
  end

  defp format_duration_seconds(seconds) when seconds < 60, do: "#{seconds}s"

  defp format_duration_seconds(seconds) when seconds < 3600 do
    minutes = div(seconds, 60)
    secs = rem(seconds, 60)
    "#{minutes}m #{secs}s"
  end

  defp format_duration_seconds(seconds) do
    hours = div(seconds, 3600)
    minutes = div(rem(seconds, 3600), 60)
    "#{hours}h #{minutes}m"
  end

  @doc """
  A byte count in binary units with one decimal: `512 B`, `1.5 KB`,
  `2.3 MB`, `1.0 GB`. A value that rounds up to 1024 of a unit moves to the
  next one (`1.0 MB`, not `1024.0 KB`). A negative count renders `0 B`.
  Anything that is not a number renders `blank` (default `-`); pass the
  placeholder the surrounding view uses for a missing value.
  """
  def format_bytes(bytes, blank \\ "-")
  def format_bytes(bytes, _blank) when is_number(bytes) and bytes < 0, do: "0 B"

  def format_bytes(bytes, _blank) when is_number(bytes) and round(bytes) < 1024,
    do: "#{round(bytes)} B"

  def format_bytes(bytes, _blank) when is_number(bytes),
    do: scaled(bytes / 1024, 1024, [" KB", " MB", " GB"])

  def format_bytes(_bytes, blank), do: blank

  @doc """
  A count in short: `842`, `12.3K`, `1.2M`. A float under a thousand keeps
  one decimal; anything that is not a number renders `0`.
  """
  def format_number(n) when is_integer(n) and n < 1_000, do: Integer.to_string(n)
  def format_number(n) when is_integer(n), do: scaled(n / 1_000, 1_000, ["K", "M"])
  def format_number(n) when is_float(n), do: scaled(n, 1_000, ["", "K", "M"])
  def format_number(_), do: "0"

  # `n` with one decimal in the first unit it stays under `base` in once
  # rounded, so 1023.96 KB reads 1.0 MB.
  defp scaled(n, base, [unit | bigger]) do
    if Float.round(n / 1, 1) < base or bigger == [] do
      one_decimal(n) <> unit
    else
      scaled(n / base, base, bigger)
    end
  end

  # `Float.round/2` then `to_string/1` writes 1000.0 as "1.0e3".
  defp one_decimal(n), do: :erlang.float_to_binary(Float.round(n / 1, 1), decimals: 1)

  @doc """
  Formats a timestamp for display in a specific timezone, or `blank` when
  there is none. A timezone that cannot be applied leaves the time in UTC.
  """
  def format_timestamp(timestamp, timezone, blank \\ "-")

  def format_timestamp(nil, _timezone, blank), do: blank

  def format_timestamp(timestamp, timezone, _blank) do
    local =
      case DateTime.shift_zone(timestamp, timezone) do
        {:ok, shifted} ->
          shifted

        {:error, reason} ->
          Logger.warning("Could not show a time in #{inspect(timezone)}: #{inspect(reason)}")
          timestamp
      end

    Calendar.strftime(local, "%Y-%m-%d %H:%M:%S")
  end

  @doc """
  Gets the timezone abbreviation for display.
  """
  def get_timezone_abbreviation(timezone) do
    case DateTime.now(timezone) do
      {:ok, dt} ->
        Calendar.strftime(dt, "%Z")

      _ ->
        # Fallback to just the timezone name if we can't get the abbreviation
        timezone
        |> String.split("/")
        |> List.last()
    end
  end

  @doc "The zone's abbreviation at `timestamp`, which daylight saving can make differ from today's."
  def timezone_abbreviation_at(timestamp, timezone) do
    case DateTime.shift_zone(timestamp, timezone) do
      {:ok, shifted} ->
        Calendar.strftime(shifted, "%Z")

      {:error, reason} ->
        Logger.warning("Cannot shift a time to #{inspect(timezone)}: #{inspect(reason)}")
        get_timezone_abbreviation(timezone)
    end
  end

  @doc """
  Strips query parameters from a URL for display purposes.
  """
  def strip_query_params(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{path: path} when not is_nil(path) -> path
      _ -> url
    end
  end

  def strip_query_params(_), do: ""

  @doc """
  Formats a duration in microseconds into a human-readable string.
  Scales to µs, ms, or seconds depending on magnitude.
  """
  def format_duration_us(nil), do: "-"
  def format_duration_us(us) when us < 1000, do: "#{us}µs"
  def format_duration_us(us) when us < 1_000_000, do: "#{one_decimal(us / 1000)}ms"

  def format_duration_us(us) do
    seconds = us / 1_000_000
    "#{:erlang.float_to_binary(seconds, decimals: 1)}s"
  end

  @doc """
  A reduction count (`Plugin.Provisional.Reductions`, the BEAM's work counter) in
  short: `842`, `12.3k`, `1.24M`. `format_reductions_exact/1` gives every
  digit, for a title.
  """
  def format_reductions(nil), do: "-"
  def format_reductions(n) when is_number(n) and n < 1000, do: "#{round(n)}"

  def format_reductions(n) when is_number(n) and n < 1_000_000,
    do: "#{:erlang.float_to_binary(n / 1000, decimals: 1)}k"

  def format_reductions(n) when is_number(n),
    do: "#{:erlang.float_to_binary(n / 1_000_000, decimals: 2)}M"

  @doc "A reduction count with every digit, thousands separated: `12,345`."
  def format_reductions_exact(nil), do: "-"

  def format_reductions_exact(n) when is_number(n) do
    n
    |> round()
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end
end
