defmodule AlterneraProxyWeb.ProxyMonitor.UrlHelpers do
  @moduledoc """
  URL building utilities for ProxyMonitor tabs.

  Provides consistent URL construction for tab navigation, filter persistence,
  state management via URL parameters, and per-tab tenant support.
  """

  alias AlterneraProxyWeb.SafeParams

  @doc """
  Builds a tenant switch path by replacing/adding tenant_id in the current URL.

  ## Examples

      iex> tenant_switch_path("/monitor?tab=recorded", "new-tenant-id")
      "/monitor?tab=recorded&tenant_id=new-tenant-id"
  """
  def tenant_switch_path(current_path, new_tenant_id) do
    uri = URI.parse(current_path)

    existing =
      if uri.query,
        do: uri.query |> URI.query_decoder() |> Enum.reject(fn {k, _} -> k == "tenant_id" end),
        else: []

    new_query = existing ++ [{"tenant_id", new_tenant_id}]
    %{uri | query: URI.encode_query(new_query)} |> URI.to_string()
  end

  @doc """
  Builds the current URI for the monitor page with all params.

  Handles special cases like list values (methods) and boolean params
  that should be preserved even when false.
  """
  def build_current_uri(params) when is_map(params) do
    if map_size(params) > 0 do
      normalized_params =
        params
        |> Enum.reject(fn
          # Keep these params even when "false"
          {"stats_collapsed", _value} -> false
          {"monitor_filters_collapsed", _value} -> false
          # Remove empty lists
          {_key, list} when is_list(list) -> list == []
          # Remove empty values
          {_key, value} -> value == ""
        end)
        |> Map.new()

      if map_size(normalized_params) > 0 do
        "/monitor?" <> SafeParams.encode_query(normalized_params)
      else
        "/monitor"
      end
    else
      "/monitor"
    end
  end

  @doc """
  Builds monitor path with a specific tab, preserving other URL params.
  """
  def build_monitor_path_with_tab(url_params, tab) do
    url_params
    |> Map.put("monitor_tab", tab)
    # The HTTP tab's viewer modals (spec 066): leaving the tab closes them.
    |> Map.drop(["trace", "pipeline_executions"])
    |> build_current_uri()
  end

  @doc """
  Parses time range from URL params.

  Returns {time_range_minutes, is_custom_range}
  """
  def parse_time_range(params, default_minutes \\ 60) do
    case params["time_range"] do
      "custom" ->
        {nil, true}

      nil ->
        {default_minutes, false}

      value when is_binary(value) ->
        case Integer.parse(value) do
          {minutes, _} -> {minutes, false}
          :error -> {default_minutes, false}
        end

      value when is_integer(value) ->
        {value, false}
    end
  end

  @doc """
  Parses date range from URL params.

  Returns {from_datetime, to_datetime} or {nil, nil} if not set.
  """
  def parse_date_range(params, timezone \\ "UTC") do
    date_from = parse_date_param(params["date_from"], timezone)
    date_to = parse_date_param(params["date_to"], timezone)
    {date_from, date_to}
  end

  @doc """
  Parses a date parameter string to DateTime.
  """
  def parse_date_param(nil, _timezone), do: nil
  def parse_date_param("", _timezone), do: nil

  def parse_date_param(date_str, timezone) when is_binary(date_str) do
    case DateTime.from_iso8601(date_str) do
      {:ok, datetime, _} ->
        datetime

      {:error, _} ->
        # Try parsing as date only
        case Date.from_iso8601(date_str) do
          {:ok, date} ->
            case DateTime.new(date, ~T[00:00:00], timezone) do
              {:ok, datetime} -> datetime
              {:error, _} -> nil
            end

          {:error, _} ->
            nil
        end
    end
  end

  def parse_date_param(_, _), do: nil
end
