defmodule AlterneraProxy.Proxy.Preparations.LimitDefaultDateRangeTest do
  @moduledoc """
  The preparation runs inside `Ash.Query.for_read/4`, BEFORE filters appended
  to the returned query and before the per-resource search-filter preparation
  turns `date_from`/`date_to` arguments into id-range filters. It must
  therefore treat those arguments as explicit user intent — otherwise its 24h
  default stacks on top of the caller's range and silently clamps any window
  wider than 24 hours (this bit the tenant-configurable
  `staleness_window_hours`).
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Proxy.HttpExchange

  # Both the preparation's default cutoff and the date_from argument render as
  # an `id >= <uuidv7>` predicate, so the count tells them apart: stacking
  # would produce two.
  defp id_gte_count(query) do
    (inspect(query.filter) |> String.split("id >= ") |> length()) - 1
  end

  test "injects the 24h id cutoff when no filters or date args are given" do
    query =
      Ash.Query.for_read(HttpExchange, :search, %{
        tenant_id: Ecto.UUID.generate(),
        limit: 5
      })

    assert id_gte_count(query) == 1
  end

  test "does not stack the 24h default on an explicit date_from (regression)" do
    date_from = DateTime.utc_now() |> DateTime.add(-72, :hour) |> DateTime.to_iso8601()

    query =
      Ash.Query.for_read(HttpExchange, :search, %{
        tenant_id: Ecto.UUID.generate(),
        limit: 5,
        date_from: date_from
      })

    assert id_gte_count(query) == 1
  end

  test "an explicit date_to alone also suppresses the default lower cutoff" do
    date_to = DateTime.utc_now() |> DateTime.to_iso8601()

    query =
      Ash.Query.for_read(HttpExchange, :search, %{
        tenant_id: Ecto.UUID.generate(),
        limit: 5,
        date_to: date_to
      })

    assert id_gte_count(query) == 0
  end
end
