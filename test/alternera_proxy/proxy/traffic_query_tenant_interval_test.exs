defmodule AlterneraProxy.Proxy.TrafficQueryTenantIntervalTest do
  @moduledoc """
  The default lookback window is ONE unit of the tenant's retention period,
  and the unit comes from `Tenant.partition_interval`. Every reader falls back
  to `:week` when the lookup misses, so a lookup that can never succeed makes
  a monthly tenant behave like a weekly one everywhere — silently, and with a
  green suite if the tests only ever exercise the fallback. Hence a real
  tenant per interval here.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers, only: [create_tenant: 1]

  alias AlterneraProxy.Proxy.TrafficQuery

  @now ~U[2026-09-03 12:00:00.000000Z]

  test "a monthly tenant gets a month, not the weekly default" do
    tenant = create_tenant(%{partition_interval: :month})

    assert TrafficQuery.default_lookback_start(tenant.id, @now) == ~U[2026-08-03 12:00:00.000000Z]
  end

  test "a daily tenant gets a day" do
    tenant = create_tenant(%{partition_interval: :day})

    assert TrafficQuery.default_lookback_start(tenant.id, @now) == ~U[2026-09-02 12:00:00.000000Z]
  end

  test "a weekly tenant gets a week" do
    tenant = create_tenant(%{partition_interval: :week})

    assert TrafficQuery.default_lookback_start(tenant.id, @now) == ~U[2026-08-27 12:00:00.000000Z]
  end
end
