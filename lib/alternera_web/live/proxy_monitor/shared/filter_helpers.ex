defmodule AlterneraWeb.ProxyMonitor.FilterHelpers do
  @moduledoc """
  Shared filter parsing and URL parameter handling for ProxyMonitor tabs.

  This module provides consistent filter handling across all monitor tabs,
  including parsing URL params, converting filters to URL params, and
  counting active filters.
  """

  alias Alternera.Proxy.TraceContext
  alias Alternera.Search.QueryBuilder

  # HTTP filter fields with their default values (empty string unless specified)
  @http_filter_fields ~w(id status protocol client_protocol direction termination upstream on_error environment url query_params headers body
                         response_time_min response_time_max request_body_size response_body_size
                         connection_id parent_exchange_id trace_id correlation_id simulation)

  @doc """
  Cleans filter params by trimming strings and normalizing empty values.
  """
  def clean_filter_params(filters) when is_map(filters) do
    filters
    |> Enum.map(fn
      {key, ""} -> {key, ""}
      {key, nil} -> {key, ""}
      {"methods", methods} when is_list(methods) -> {"methods", methods}
      {"methods", _} -> {"methods", []}
      {key, value} when is_binary(value) -> {key, String.trim(value)}
      {key, value} -> {key, value}
    end)
    |> Map.new()
  end

  def clean_filter_params(filters), do: filters

  @doc """
  Loads HTTP exchange filters from URL params with defaults.
  """
  def load_http_filters_from_params(params, default_filters) do
    methods = normalize_methods_param(params, default_filters)

    # Build filter map from standard fields
    filter_map = build_filter_map(@http_filter_fields, params)

    default_filters
    |> Map.merge(filter_map)
    |> Map.merge(%{
      "methods" => methods,
      "row_limit" => params["row_limit"] || "10"
    })
    |> clean_filter_params()
  end

  # Build a filter map from a list of field names, defaulting to empty string
  defp build_filter_map(fields, params) do
    Map.new(fields, fn field -> {field, params[field] || ""} end)
  end

  @doc """
  Loads WebSocket message filters from URL params with defaults.

  The URL and Direction filters are read from `msg_url` and `msg_direction`:
  `url` and `direction` are the HTTP tab's, and every monitor tab shares one
  query string.
  """
  def load_ws_message_filters_from_params(params, default_filters) do
    default_filters
    |> Map.merge(%{
      "session_id" => params["session_id"] || "",
      "url" => params["msg_url"] || "",
      "direction" => params["msg_direction"] || "all",
      "message_type" => params["message_type"] || "all",
      "payload" => params["payload"] || "",
      "size_min" => params["size_min"] || "",
      "size_max" => params["size_max"] || ""
    })
  end

  @doc """
  Counts active (non-empty, non-default) filters.
  """
  def count_active_filters(filters, defaults \\ %{}) do
    filters
    |> Enum.count(fn {key, value} ->
      default = Map.get(defaults, key, "")

      cond do
        is_list(value) -> value != []
        value == "" -> false
        value == nil -> false
        value == default -> false
        true -> true
      end
    end)
  end

  @doc """
  Normalizes methods param from various formats (array, comma-separated string, etc).
  """
  def normalize_methods_param(params, default_filters) do
    cond do
      # From URL query string: methods[]=POST&methods[]=GET
      is_list(params["methods[]"]) ->
        params["methods[]"]

      # From form or already normalized
      is_list(params["methods"]) ->
        params["methods"]

      # Comma-separated string
      is_binary(params["methods"]) and params["methods"] != "" ->
        String.split(params["methods"], ",")

      # Default
      true ->
        default_filters["methods"] || []
    end
  end

  @doc """
  Default filters for HTTP exchanges.
  """
  def default_http_filters do
    %{
      "id" => "",
      "methods" => [],
      "status" => "",
      "protocol" => "",
      "client_protocol" => "",
      "direction" => "",
      "termination" => "",
      "upstream" => "",
      "on_error" => "",
      "environment" => "",
      "url" => "",
      "query_params" => "",
      "headers" => "",
      "body" => "",
      "response_time_min" => "",
      "response_time_max" => "",
      "request_body_size" => "",
      "response_body_size" => "",
      "connection_id" => "",
      "parent_exchange_id" => "",
      "trace_id" => "",
      "correlation_id" => "",
      "simulation" => "",
      "row_limit" => "10"
    }
  end

  @doc """
  Default filters for WebSocket sessions.
  """
  def default_ws_session_filters do
    %{
      "url" => "",
      "status" => "all",
      "upstream_host" => "",
      "inbound_connection_id" => ""
    }
  end

  @doc """
  Default filters for WebSocket messages.
  """
  def default_ws_message_filters do
    %{
      "session_id" => "",
      "url" => "",
      "direction" => "all",
      "message_type" => "all",
      "payload" => "",
      "size_min" => "",
      "size_max" => ""
    }
  end

  @doc """
  Time range options for filter dropdowns.
  Consistent across all monitor tabs and search.
  Returns a list of {label, value} tuples.
  """
  def time_range_options do
    [
      {"Last 1 minute", "1"},
      {"Last 10 minutes", "10"},
      {"Last 1 hour", "60"},
      {"Last 8 hours", "480"},
      {"Today", "today"},
      {"Last 24 hours", "1440"},
      {"Last 3 days", "4320"},
      {"This week", "week"},
      {"Last 7 days", "10080"},
      {"This month", "month"},
      {"Last 30 days", "43200"},
      {"Custom", "custom"}
    ]
  end

  def validate_size_field(errors, filters, key, atom_key) do
    case filters[key] do
      value when is_binary(value) and value != "" ->
        case QueryBuilder.validate_size_filter(value) do
          {:error, msg} -> Map.put(errors, atom_key, msg)
          :ok -> errors
        end

      _ ->
        errors
    end
  end

  @doc """
  Validates that both date_from and date_to are present for custom date ranges.
  Returns an updated filter_errors map with :date_from and :date_to keys set or cleared.
  """
  def validate_date_range_fields(filter_errors, date_from, date_to) do
    filter_errors
    |> Map.drop([:date_from, :date_to])
    |> then(fn e ->
      if date_from == "" or is_nil(date_from),
        do: Map.put(e, :date_from, "From date is required"),
        else: e
    end)
    |> then(fn e ->
      if date_to == "" or is_nil(date_to),
        do: Map.put(e, :date_to, "To date is required"),
        else: e
    end)
    |> then(fn e ->
      both_present = date_from not in ["", nil] and date_to not in ["", nil]

      # Lexicographic comparison works correctly here because datetime-local inputs
      # always produce ISO 8601 strings (e.g. "2026-03-14T10:00") in the same timezone,
      # which sort the same way as their chronological order.
      if both_present and date_from >= date_to,
        do: Map.put(e, :date_from, "From date must be before To date"),
        else: e
    end)
  end

  def validate_uuid_field(errors, filters, key, atom_key) do
    case filters[key] do
      value when is_binary(value) and value != "" ->
        case QueryBuilder.validate_uuid_filter(value) do
          {:error, msg} -> Map.put(errors, atom_key, msg)
          :ok -> errors
        end

      _ ->
        errors
    end
  end

  @doc """
  Validates a trace filter (feature 054): 32 hex digits, a dashed UUID or a
  whole `traceparent` value, as `TraceContext.from_input/1` reads them.
  """
  def validate_trace_field(errors, filters, key, atom_key) do
    case filters[key] do
      value when is_binary(value) and value != "" ->
        case TraceContext.from_input(value) do
          {:ok, _trace_id} ->
            errors

          :error ->
            Map.put(errors, atom_key, "must be 32 hex digits, a UUID or a traceparent")
        end

      _ ->
        errors
    end
  end

  def default_custom_date_range(date_from, date_to, timezone) do
    now = DateTime.utc_now()

    date_from =
      if date_from == "" or is_nil(date_from),
        do: format_datetime_local(DateTime.add(now, -10, :hour), timezone),
        else: date_from

    date_to =
      if date_to == "" or is_nil(date_to),
        do: format_datetime_local(now, timezone),
        else: date_to

    {date_from, date_to}
  end

  def format_datetime_local(%DateTime{} = dt, timezone) do
    local_dt = DateTime.shift_zone!(dt, timezone)
    local_dt |> DateTime.truncate(:second) |> Calendar.strftime("%Y-%m-%dT%H:%M")
  end

  @zoom_history_limit 20

  @doc """
  Pushes the range a timeline zoom is leaving onto the zoom-out stack.

  The newest entry is first, so the Zoom out button pops the head. The stack
  keeps the last #{@zoom_history_limit} ranges; one entry per drag is plenty,
  and an unbounded list would grow for as long as the page stays open.
  """
  def push_zoom_history(history, entry) when is_list(history) do
    [entry | Enum.take(history, @zoom_history_limit - 1)]
  end
end
