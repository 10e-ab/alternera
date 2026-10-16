defmodule ReactiveProxyWeb.ProxyMonitor.Shared.ScanCap do
  @moduledoc """
  Shared scan cap logic for monitor tabs.

  When column filters are active, limits the query window to the most recent N rows
  (configurable per-tenant via `monitor_max_scan_rows`). This uses the PK index
  (tenant_id, id) so the lookup itself is fast — it just reads the index, not row data.
  """

  require Logger
  import Ecto.Query, only: [from: 2]

  alias ReactiveProxy.Partition.UUIDv7
  alias ReactiveProxy.Settings

  # Same indirection as `SearchLive.search_repo/0` and `Timeline.repo/0`, and
  # for the same reason: read from application env so every process sees it.
  # Production leaves `:search_repo` unset and gets `SearchRepo` (separate pool,
  # own statement_timeout). The test env points it at the sandboxed `Repo` —
  # without this, the cap query ran against COMMITTED data outside the test's
  # sandbox transaction, on a pool of 2 shared by every concurrent test, which
  # stalled monitor mounts for ~1s a time on dropped checkouts.
  defp repo, do: Application.get_env(:reactive_proxy, :search_repo, ReactiveProxy.SearchRepo)

  # Allowlist of tables that may be passed to scan_cap_cutoff/5, and that the
  # Search page's schemaless queries may name (allowed_tables/0). Ecto
  # interpolates table names directly into SQL (not as bind parameters), so
  # we guard against injection by rejecting unknown tables. The two
  # connection tables are here for Search; the monitor's Connections tab
  # applies no scan cap.
  @allowed_tables ~w(http_exchanges websocket_sessions websocket_messages certificate_errors
                     pipeline_executions inbound_connections outbound_connections)

  @doc """
  The traffic tables a raw, schemaless query may name. `SearchLive` checks
  its chunk-boundary and timeline base queries against this list for the
  same reason `scan_cap_cutoff/5` does: the name is interpolated into SQL.
  """
  @spec allowed_tables() :: [String.t()]
  def allowed_tables, do: @allowed_tables

  @doc """
  Conditionally tighten the date range when column filters are active.

  Returns `{from_date, scan_capped_from, scan_cap_limit}` where:
  - `from_date` — the (possibly tightened) start of the time window
  - `scan_capped_from` — the cutoff DateTime if scan was capped, or nil
  - `scan_cap_limit` — the max_scan_rows value if capped, or nil

  ## Options
  - `:table` — the raw table name (e.g. "websocket_sessions")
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
        table: Keyword.fetch!(opts, :table)
      )
    else
      {from_date, nil, nil}
    end
  end

  @doc """
  Find the ID at the Nth most recent row, extract its timestamp, and use it as a tighter from_date.
  """
  def scan_cap_cutoff(from_date, to_date, tenant_id, max_scan_rows, opts) do
    table = Keyword.fetch!(opts, :table)

    cond do
      table not in @allowed_tables ->
        raise ArgumentError, "[ScanCap] disallowed table: #{inspect(table)}"

      # The budget IS the offset, and Ecto reads `offset: ^nil` as no offset at
      # all rather than raising — so a nil or zero budget would make the query
      # return the NEWEST row and cap the window at the last millisecond of
      # traffic. Capping at nothing is the only safe reading of "no budget".
      not (is_integer(max_scan_rows) and max_scan_rows > 0) ->
        Logger.warning(
          "[ScanCap] #{table}: row budget #{inspect(max_scan_rows)} cannot cap anything, " <>
            "leaving the date range alone"
        )

        {from_date, nil, nil}

      true ->
        do_scan_cap_cutoff(from_date, to_date, tenant_id, max_scan_rows, table)
    end
  end

  defp do_scan_cap_cutoff(from_date, to_date, tenant_id, max_scan_rows, table) do
    case Ecto.UUID.dump(tenant_id) do
      {:ok, tenant_uuid} ->
        do_scan_cap_query(from_date, to_date, tenant_uuid, max_scan_rows, table)

      :error ->
        Logger.warning("[ScanCap] Invalid tenant_id #{inspect(tenant_id)}, skipping scan cap")
        {from_date, nil, nil}
    end
  end

  defp do_scan_cap_query(from_date, to_date, tenant_uuid, max_scan_rows, table) do
    # Use id (UUIDv7, time-ordered) for ordering and boundary detection
    query =
      from(e in table,
        where: e.tenant_id == ^tenant_uuid,
        order_by: [desc: e.id],
        offset: ^max_scan_rows,
        limit: 1,
        # `type/2`, because this query is SCHEMALESS: `from(e in table, ...)`
        # over a string source gives Ecto no type information, so a bare
        # `e.id` comes back as the raw 16 bytes rather than the canonical
        # "xxxxxxxx-xxxx-..." string. `UUIDv7.to_datetime/1` dumps a string,
        # so it answered `{:error, :invalid_uuid}` for every row and the cap
        # below silently never capped. The `id` BOUNDS a few lines down have
        # always carried `type(..., :binary_id)`; the projection needs it too.
        select: type(e.id, :binary_id)
      )

    query =
      if from_date do
        from_id = UUIDv7.from_datetime(from_date)
        from(e in query, where: e.id >= type(^from_id, :binary_id))
      else
        query
      end

    query =
      if to_date do
        to_id = UUIDv7.upper_bound(to_date)
        from(e in query, where: e.id <= type(^to_id, :binary_id))
      else
        query
      end

    case repo().one(query, timeout: 2_000) do
      nil ->
        # Fewer than max_scan_rows in range — no cap needed
        {from_date, nil, nil}

      cutoff_id when is_binary(cutoff_id) ->
        case UUIDv7.to_datetime(cutoff_id) do
          {:ok, cutoff_dt} ->
            if from_date && DateTime.compare(from_date, cutoff_dt) == :gt do
              {from_date, nil, nil}
            else
              {cutoff_dt, cutoff_dt, max_scan_rows}
            end

          {:error, reason} ->
            # Until the projection above carried `type/2` this fired on EVERY
            # call, so a log here would have been pure noise. Now it should
            # never fire, which is exactly what makes a stray one worth
            # seeing: an id in this table that is not a decodable UUIDv7.
            Logger.warning(
              "[ScanCap] #{table}: cutoff id #{inspect(cutoff_id)} did not decode " <>
                "(#{inspect(reason)}), leaving the date range alone"
            )

            {from_date, nil, nil}
        end
    end
  rescue
    # ONLY a database that cannot answer right now. The cap is an optimisation
    # with a 2s timeout, so degrading to the untightened range beats breaking
    # the page — and the row LIMIT in `LimitDefaultDateRange` still applies, so
    # "no cap" was never "unbounded".
    #
    # There is deliberately NO catch-all below. Everything else reaching here —
    # an `ArgumentError` from a bad bound, a `FunctionClauseError` after a
    # refactor, an `Ecto.QueryError`, a `DBConnection.OwnershipError` from a
    # call that bypassed `repo/0` — is OUR bug, and a bug that returns a
    # plausible `{from_date, nil, nil}` is invisible: the test logger is
    # `:none` (config/test.exs), so the only evidence is suppressed in the one
    # environment that should catch it. That is how the schemaless-uuid defect
    # in 4b68804b shipped. Let them propagate.
    e in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning(
        "[ScanCap] Scan cap query timed out for #{table}, using original date range: #{Exception.message(e)}"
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
