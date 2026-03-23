defmodule ReactiveProxy.Mcp.QueryGuards do
  @moduledoc """
  Shared validation helpers for bounded traffic queries in MCP tools.

  All traffic data queries must require either (tenant + date interval) OR (tenant + id).
  This prevents unbounded scans on high-volume traffic tables.
  """

  require Logger

  @doc """
  Validates that the query arguments include either an ID or a date range.
  Returns `:ok` or `{:error, message}`.

  Accepts multiple ID field names to check (e.g., :id, :request_id, :session_id).
  """
  def validate_bounded_query(arguments, id_fields \\ [:id, :request_id]) do
    has_id = Enum.any?(id_fields, fn field -> not empty?(arguments[field]) end)

    has_date_from = not empty?(arguments[:date_from])
    has_hours = is_integer(arguments[:hours]) and arguments[:hours] > 0

    if has_id or has_date_from or has_hours do
      :ok
    else
      {:error,
       "Query requires either an ID or a date range (date_from/date_to or hours). " <>
         "This prevents unbounded scans on traffic tables."}
    end
  end

  @doc """
  Converts a :hours argument into a :date_from DateTime.
  Returns `{from_date, to_date}` where either may be nil.
  """
  def resolve_date_range(arguments, parse_fn) do
    from_date = parse_fn.(arguments[:date_from])
    to_date = parse_fn.(arguments[:date_to])

    hours = arguments[:hours]

    from_date =
      if is_nil(from_date) and is_integer(hours) and hours > 0 do
        DateTime.add(DateTime.utc_now(), -hours * 3600, :second)
      else
        from_date
      end

    {from_date, to_date}
  end

  @doc """
  Applies scan cap to tighten the from_date when column filters are active.
  Uses the same ScanCap logic as the monitor UI to prevent scanning millions of rows.

  Returns `{from_date, to_date}` with potentially tightened from_date.
  """
  def apply_scan_cap(from_date, to_date, tenant_id, table, filter_count)
      when is_binary(tenant_id) and filter_count > 0 do
    alias ReactiveProxyWeb.ProxyMonitor.Shared.ScanCap

    case ScanCap.scan_cap_cutoff(from_date, to_date, tenant_id, nil, table: table) do
      {tightened_from, _scan_capped_from, _cap_limit} ->
        {tightened_from, to_date}
    end
  rescue
    error ->
      Logger.warning("ScanCap failed for #{table}: #{Exception.message(error)}")
      {from_date, to_date}
  end

  def apply_scan_cap(from_date, to_date, _tenant_id, _table, _filter_count) do
    {from_date, to_date}
  end

  defp empty?(nil), do: true
  defp empty?(""), do: true
  defp empty?(_), do: false
end
