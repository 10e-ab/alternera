defmodule AlterneraProxy.Proxy.Errors.TimeRangeRequired do
  @moduledoc """
  Raised when a read against a partitioned traffic table carries no time
  bound.

  Traffic tables (`http_exchanges`, `websocket_messages`, `inbound_connections`,
  …) are range-partitioned on their UUIDv7 primary key, so a query that
  constrains neither the id nor a timestamp cannot prune partitions: Postgres
  scans every partition the tenant owns. On a busy installation that is
  gigabytes per table, and the symptom is never a wrong answer — it is a
  request that holds a database connection until something times out.

  The same defect has now been found and hand-fixed three times (the proxy-user
  usage stats, the IP-address usage stats, and `ProxyUser.destroy`'s
  "has this user been used?" guard, which 500ed identity rotation and failed
  every mtls load run). This error exists so the fourth one is impossible:
  the bound is a precondition of reading these resources, enforced by
  `AlterneraProxy.Proxy.Preparations.RequireTimeRange` on every read action.

  A caller that genuinely must scan without a bound says so explicitly:

      Ash.Query.put_context(query, :unbounded_traffic_scan, "retention sweep")

  which is greppable, reviewable, and impossible to do by accident.
  """
  use Splode.Error,
    fields: [:resource, :fields],
    class: :invalid

  def message(%{resource: resource, fields: fields}) do
    """
    #{inspect(resource)} is a partitioned traffic table and was read without a time bound.

    Add a filter on the primary key or on one of: #{Enum.map_join(fields, ", ", &inspect/1)} \
    (a `date_from`/`date_to` argument counts too — it becomes an id-range filter).

    If this read genuinely must cover all history, mark it deliberate:

        Ash.Query.put_context(query, :unbounded_traffic_scan, "<why>")
    """
  end
end
