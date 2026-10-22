defmodule ReactiveProxyWeb.ProxyMonitor.Shared.FormatHelpers do
  @moduledoc """
  Shared formatting helper functions for proxy monitor components.
  """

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
  Formats byte sizes into human-readable format.
  """
  def format_bytes(nil), do: "0 B"
  def format_bytes(bytes) when bytes < 1024, do: "#{bytes} B"
  def format_bytes(bytes) when bytes < 1024 * 1024, do: "#{Float.round(bytes / 1024, 1)} KB"
  def format_bytes(bytes), do: "#{Float.round(bytes / (1024 * 1024), 2)} MB"

  @doc """
  Formats a timestamp for display in a specific timezone.
  """
  def format_timestamp(nil, _timezone), do: "-"

  def format_timestamp(timestamp, timezone) do
    timestamp
    |> DateTime.shift_zone!(timezone)
    |> Calendar.strftime("%Y-%m-%d %H:%M:%S")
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
  def format_duration_us(us) when us < 1_000_000, do: "#{Float.round(us / 1000, 1)}ms"

  def format_duration_us(us) do
    seconds = us / 1_000_000
    "#{:erlang.float_to_binary(seconds, decimals: 1)}s"
  end

  @doc """
  A reduction count (`Pipelines.Reductions`, the BEAM's work counter) in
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
