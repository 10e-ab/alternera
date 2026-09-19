defmodule ReactiveProxy.Mcp.QueryGuards do
  @moduledoc """
  Shared validation helpers for bounded traffic queries in MCP tools.

  All traffic data queries must require either (tenant + date interval) OR (tenant + id).
  This prevents unbounded scans on high-volume traffic tables.
  """

  require Logger

  alias ReactiveProxy.Proxy.TrafficQuery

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

  ## Options

    * `:tenant_id` — the tenant the query runs against.
    * `:primary_key` — the argument (or arguments) carrying the row's PRIMARY
      KEY, if this tool has one.

  `validate_bounded_query/2` accepts a business key — a `session_id`, a
  `request_id` — as the caller's bound. That satisfies the operator's intent
  but not the database's: traffic tables are partitioned by a time-ordered
  `id`, so a `session_id`-only query reads every partition and
  `RequireTimeRange` refuses it, turning a reasonable lookup into an error.
  So when the caller gave no time range and no primary key, the window falls
  back to ONE unit of the tenant's retention period rather than to nothing.
  A query bounded by the primary key needs no window: an id prunes on its own,
  and narrowing it would hide a row the caller asked for BY id.
  """
  def resolve_date_range(arguments, parse_fn, opts \\ []) do
    from_date = parse_fn.(arguments[:date_from])
    to_date = parse_fn.(arguments[:date_to])

    hours = arguments[:hours]

    from_date =
      cond do
        from_date ->
          from_date

        is_integer(hours) and hours > 0 ->
          DateTime.add(DateTime.utc_now(), -hours * 3600, :second)

        primary_key_given?(arguments, opts) ->
          nil

        true ->
          # Anchored on `to_date`, not on now: a caller asking for a business
          # key up to some past date would otherwise get `id >= now - 1 unit`
          # AND `id <= that date` — an unsatisfiable range that reports zero
          # rows instead of the ones it used to return.
          TrafficQuery.default_lookback_start(
            opts[:tenant_id],
            to_date || DateTime.utc_now()
          )
      end

    {from_date, to_date}
  end

  defp primary_key_given?(arguments, opts) do
    opts
    |> Keyword.get(:primary_key, [])
    |> List.wrap()
    |> Enum.any?(fn field -> not empty?(arguments[field]) end)
  end

  @doc """
  Applies scan cap to tighten the from_date when column filters are active.
  Uses the same ScanCap logic as the monitor UI to prevent scanning millions of rows.

  Returns `{from_date, to_date}` with potentially tightened from_date.
  """
  def apply_scan_cap(from_date, to_date, tenant_id, table, filter_count)
      when is_binary(tenant_id) and filter_count > 0 do
    alias ReactiveProxyWeb.ProxyMonitor.Shared.ScanCap

    # The tenant's own budget, as the monitor uses. This used to pass `nil`,
    # which reads as "no offset" in the cap query — harmless only while the
    # cutoff could not be decoded at all, and a window collapsed to the newest
    # row the moment that was fixed.
    max_scan_rows = ReactiveProxy.Settings.get_monitor_max_scan_rows(tenant_id)

    case ScanCap.scan_cap_cutoff(from_date, to_date, tenant_id, max_scan_rows, table: table) do
      {tightened_from, _scan_capped_from, _cap_limit} ->
        {tightened_from, to_date}
    end
  rescue
    # Same policy as `ScanCap` itself: tolerate a database that cannot answer
    # right now, let our own bugs propagate. This clause still earns its keep
    # after `scan_cap_cutoff/5` was narrowed, because the `Settings` lookup
    # above is also a read that can fail.
    #
    # A catch-all here would have made that narrowing inert for this caller:
    # every exception `ScanCap` stopped swallowing would have been swallowed
    # one frame higher instead, with the same plausible `{from_date, to_date}`
    # and the same silence.
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning(
        "ScanCap query timed out for #{table}, using original date range: #{Exception.message(error)}"
      )

      {from_date, to_date}
  end

  def apply_scan_cap(from_date, to_date, _tenant_id, _table, _filter_count) do
    {from_date, to_date}
  end

  defp empty?(nil), do: true
  defp empty?(""), do: true
  defp empty?(_), do: false
end
