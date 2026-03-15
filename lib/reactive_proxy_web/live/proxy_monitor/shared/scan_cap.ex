defmodule ReactiveProxyWeb.ProxyMonitor.Shared.ScanCap do
  @moduledoc """
  Shared scan cap logic for monitor tabs.

  When column filters are active, limits the query window to the most recent N rows
  (configurable per-tenant via `monitor_max_scan_rows`). This uses the PK index
  (tenant_id, timestamp, id) so the lookup itself is fast — it just reads the index,
  not row data.
  """

  require Logger
  import Ecto.Query, only: [from: 2]

  alias ReactiveProxy.Settings

  # Allowlist of tables that may be passed to scan_cap_cutoff/5.
  # Ecto interpolates table names directly into SQL (not as bind parameters),
  # so we guard against injection by rejecting unknown tables.
  @allowed_tables ~w(http_exchanges websocket_sessions websocket_messages certificate_errors rule_executions)

  @doc """
  Conditionally tighten the date range when column filters are active.

  Returns `{from_date, scan_capped_from, scan_cap_limit}` where:
  - `from_date` — the (possibly tightened) start of the time window
  - `scan_capped_from` — the cutoff DateTime if scan was capped, or nil
  - `scan_cap_limit` — the max_scan_rows value if capped, or nil

  ## Options
  - `:table` — the raw table name (e.g. "websocket_sessions")
  - `:timestamp_column` — the timestamp column atom (e.g. :connected_at)
  - `:active_filter_count` — number of active column filters (required)
  """
  def maybe_tighten_date_range(from_date, _to_date, _opts, tenant_id)
      when is_nil(tenant_id) do
    {from_date, nil, nil}
  end

  def maybe_tighten_date_range(from_date, to_date, opts, tenant_id) do
    active_filter_count = Keyword.fetch!(opts, :active_filter_count)

    if active_filter_count > 0 do
      max_scan_rows = Settings.get_monitor_max_scan_rows(tenant_id)

      scan_cap_cutoff(from_date, to_date, tenant_id, max_scan_rows,
        table: Keyword.fetch!(opts, :table),
        timestamp_column: Keyword.fetch!(opts, :timestamp_column)
      )
    else
      {from_date, nil, nil}
    end
  end

  @doc """
  Find the timestamp at the Nth most recent row and use it as a tighter from_date.
  """
  def scan_cap_cutoff(from_date, to_date, tenant_id, max_scan_rows, opts) do
    table = Keyword.fetch!(opts, :table)
    ts_col = Keyword.fetch!(opts, :timestamp_column)

    if table in @allowed_tables do
      do_scan_cap_cutoff(from_date, to_date, tenant_id, max_scan_rows, table, ts_col)
    else
      raise ArgumentError, "[ScanCap] disallowed table: #{inspect(table)}"
    end
  end

  defp do_scan_cap_cutoff(from_date, to_date, tenant_id, max_scan_rows, table, ts_col) do
    case Ecto.UUID.dump(tenant_id) do
      {:ok, tenant_uuid} ->
        do_scan_cap_query(from_date, to_date, tenant_uuid, max_scan_rows, table, ts_col)

      :error ->
        Logger.warning("[ScanCap] Invalid tenant_id #{inspect(tenant_id)}, skipping scan cap")
        {from_date, nil, nil}
    end
  end

  defp do_scan_cap_query(from_date, to_date, tenant_uuid, max_scan_rows, table, ts_col) do
    query =
      from(e in table,
        where: e.tenant_id == ^tenant_uuid,
        order_by: [{:desc, field(e, ^ts_col)}],
        offset: ^max_scan_rows,
        limit: 1,
        select: field(e, ^ts_col)
      )

    query =
      if from_date,
        do: from(e in query, where: field(e, ^ts_col) >= ^from_date),
        else: query

    query =
      if to_date,
        do: from(e in query, where: field(e, ^ts_col) <= ^to_date),
        else: query

    case ReactiveProxy.SearchRepo.one(query, timeout: 2_000) do
      nil ->
        # Fewer than max_scan_rows in range — no cap needed
        {from_date, nil, nil}

      cutoff_at ->
        # Raw Ecto may return NaiveDateTime or DateTime depending on column type.
        cutoff_dt =
          case cutoff_at do
            %NaiveDateTime{} = ndt -> DateTime.from_naive!(ndt, "Etc/UTC")
            %DateTime{} = dt -> dt
          end

        # Use the tighter boundary (most recent of from_date and cutoff)
        if from_date && DateTime.compare(from_date, cutoff_dt) == :gt do
          {from_date, nil, nil}
        else
          {cutoff_dt, cutoff_dt, max_scan_rows}
        end
    end
  rescue
    e in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning(
        "[ScanCap] Scan cap query timed out for #{table}, using original date range: #{Exception.message(e)}"
      )

      {from_date, nil, nil}

    e ->
      Logger.error(
        "[ScanCap] Scan cap query failed for #{table}, using original date range: #{Exception.message(e)}"
      )

      {from_date, nil, nil}
  end

  @doc """
  Format a scan cap cutoff datetime for display in the template.
  """
  def format_scan_cap_time(dt, timezone) do
    case DateTime.shift_zone(dt, timezone) do
      {:ok, shifted} -> Calendar.strftime(shifted, "%b %d, %H:%M")
      {:error, _} -> Calendar.strftime(dt, "%b %d, %H:%M UTC")
    end
  end

  @doc """
  Build a /search URL from the current monitor URI's query parameters.
  """
  def search_url_from_current_uri(%URI{query: query}) when is_binary(query),
    do: "/search?" <> query

  def search_url_from_current_uri(%URI{}), do: "/search"

  def search_url_from_current_uri(uri) when is_binary(uri) do
    case URI.parse(uri) do
      %URI{query: query} when is_binary(query) -> "/search?" <> query
      _ -> "/search"
    end
  end

  def search_url_from_current_uri(_), do: "/search"
end
