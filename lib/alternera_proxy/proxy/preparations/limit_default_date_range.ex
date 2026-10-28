defmodule AlterneraProxy.Proxy.Preparations.LimitDefaultDateRange do
  @moduledoc """
  Preparation that:
  1. Limits read queries to the last 24 hours by default when no date filter is provided
  2. Applies scan cap (max_scan_rows) to prevent unbounded scans on traffic tables

  The cap here is a row LIMIT on the query, sharing only the tenant's
  `monitor_max_scan_rows` budget with the monitor UI. It is not
  `ProxyMonitor.Shared.ScanCap`, which narrows the TIME WINDOW to the most
  recent N rows by reading the id at that offset.
  """

  use Ash.Resource.Preparation

  require Logger

  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Settings

  @default_hours 24
  @default_max_scan_rows 1_000_000

  def prepare(query, _opts, _context) do
    tenant_id = query.tenant

    query =
      if has_explicit_filter?(query) or has_explicit_date_args?(query) do
        query
      else
        # No explicit filter — default to last 24 hours
        cutoff = DateTime.add(DateTime.utc_now(), -@default_hours * 3600, :second)
        cutoff_id = UUIDv7.from_datetime(cutoff)
        Ash.Query.do_filter(query, id: [greater_than_or_equal: cutoff_id])
      end

    # Always apply scan cap to prevent unbounded queries
    apply_scan_cap(query, tenant_id)
  end

  # Explicit date_from/date_to ARGUMENTS are user intent too, but they are not
  # visible in query.filter yet: this preparation runs inside for_read BEFORE
  # the per-resource search-filter preparation turns them into id-range
  # filters. Without this check the 24h default stacks on top of the caller's
  # range and silently clamps any range wider than 24h (AND semantics).
  # Actions without these arguments return nil here and are unaffected.
  defp has_explicit_date_args?(query) do
    Ash.Query.get_argument(query, :date_from) != nil or
      Ash.Query.get_argument(query, :date_to) != nil
  end

  # Check if the query has explicit user-supplied filters beyond just tenant_id.
  # Ash multitenancy adds a tenant_id filter automatically, so we need to check
  # for additional filters that indicate user intent.
  defp has_explicit_filter?(query) do
    case query.filter do
      nil -> false
      filter -> has_non_tenant_predicates?(filter)
    end
  end

  defp has_non_tenant_predicates?(filter) do
    filter
    |> Ash.Filter.list_predicates()
    |> Enum.any?(fn predicate ->
      field = predicate.attribute || predicate
      field_name = if is_atom(field), do: field, else: Map.get(field, :name)
      field_name != :tenant_id
    end)
  rescue
    _ ->
      # If we can't inspect the filter structure, assume it has real filters
      # to avoid accidentally applying the 24h default on filtered queries
      true
  end

  defp apply_scan_cap(query, nil), do: query

  defp apply_scan_cap(query, tenant_id) do
    max_scan_rows = Settings.get_monitor_max_scan_rows(tenant_id) || @default_max_scan_rows

    case query.limit do
      nil ->
        Ash.Query.limit(query, max_scan_rows)

      existing when existing > max_scan_rows ->
        Ash.Query.limit(query, max_scan_rows)

      _ ->
        query
    end
  rescue
    error ->
      Logger.warning("ScanCap failed for tenant #{tenant_id}: #{Exception.message(error)}")
      query
  end
end
