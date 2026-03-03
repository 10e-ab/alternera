defmodule ReactiveProxyWeb.ProxyMonitor.UrlHelpers do
  @moduledoc """
  URL building utilities for ProxyMonitor tabs.

  Provides consistent URL construction for tab navigation, filter persistence,
  state management via URL parameters, and per-tab tenant support.
  """

  alias ReactiveProxyWeb.SafeParams

  @doc """
  Adds tenant_id to a path if present in socket assigns.

  This ensures tenant context is preserved across navigation when using
  per-tab tenant selection via URL parameters.

  ## Examples

      iex> with_tenant("/monitor", %{assigns: %{current_tenant_id: "abc-123"}})
      "/monitor?tenant_id=abc-123"

      iex> with_tenant("/monitor?tab=recorded", %{assigns: %{current_tenant_id: "abc-123"}})
      "/monitor?tab=recorded&tenant_id=abc-123"

      iex> with_tenant("/monitor", nil)
      "/monitor"
  """
  def with_tenant(path, socket_or_tenant_id) do
    tenant_id =
      case socket_or_tenant_id do
        %{assigns: %{current_tenant_id: id}} when is_binary(id) -> id
        id when is_binary(id) and id != "" -> id
        _ -> nil
      end

    if tenant_id do
      uri = URI.parse(path)

      existing =
        if uri.query,
          do: uri.query |> URI.query_decoder() |> Enum.reject(fn {k, _} -> k == "tenant_id" end),
          else: []

      new_query = existing ++ [{"tenant_id", tenant_id}]
      %{uri | query: URI.encode_query(new_query)} |> URI.to_string()
    else
      path
    end
  end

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
  Extracts tenant_id from URL params if present.
  """
  def get_tenant_from_params(params) do
    Map.get(params, "tenant_id")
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
          {"paused", _value} -> false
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
    |> build_current_uri()
  end

  @doc """
  Builds monitor path with updated filters, preserving tab and other params.
  """
  def build_monitor_path_with_filters(url_params, tab, filter_params) do
    url_params
    |> Map.put("monitor_tab", tab)
    |> Map.merge(filter_params)
    |> build_current_uri()
  end

  @doc """
  Merges filter params into URL params, handling list values correctly.
  """
  def merge_filter_params(url_params, filter_params) do
    filter_params
    |> Enum.reduce(url_params, fn
      {key, value}, acc when is_list(value) and value != [] ->
        Map.put(acc, key, value)

      {key, value}, acc when is_binary(value) and value != "" ->
        Map.put(acc, key, value)

      {key, _empty}, acc ->
        Map.delete(acc, key)
    end)
  end

  @doc """
  Removes filter params from URL params.
  """
  def remove_filter_params(url_params, filter_keys) when is_list(filter_keys) do
    Enum.reduce(filter_keys, url_params, fn key, acc ->
      Map.delete(acc, key)
    end)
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

  @doc """
  Formats DateTime to ISO8601 string for URL params.
  """
  def format_date_for_url(nil), do: nil
  def format_date_for_url(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  def format_date_for_url(%Date{} = d), do: Date.to_iso8601(d)

  @doc """
  Parses boolean URL param with default.
  """
  def parse_bool_param(nil, default), do: default
  def parse_bool_param("true", _default), do: true
  def parse_bool_param("false", _default), do: false
  def parse_bool_param(value, _default) when is_boolean(value), do: value
  def parse_bool_param(_, default), do: default

  @doc """
  Parses integer URL param with default.
  """
  def parse_int_param(nil, default), do: default
  def parse_int_param("", default), do: default

  def parse_int_param(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {num, _} -> num
      :error -> default
    end
  end

  def parse_int_param(value, _default) when is_integer(value), do: value
  def parse_int_param(_, default), do: default
end
