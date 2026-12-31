defmodule Alternera.Workers.StorageLimitCheckerTest do
  @moduledoc """
  The notifications about what a tenant stores: a warning from 80 % of a
  limit, an error at it, and none below.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Monitoring.SystemNotifications
  alias Alternera.ScopedEnv
  alias Alternera.StorageUsage
  alias Alternera.Workers.StorageLimitChecker
  alias Alternera.Workers.StorageReport

  setup do
    ScopedEnv.put_test_override(:storage_limits,
      min_free_disk_bytes: 0,
      recorded_files_max_bytes: 1_000
    )

    {:ok, tenant: create_tenant()}
  end

  defp notice(tenant),
    do:
      SystemNotifications.fetch_active(StorageLimitChecker.reference(:recorded_files),
        tenant_id: tenant.id
      )

  test "come at 80 %, get worse at the limit and go below it", %{tenant: tenant} do
    StorageUsage.add(tenant.id, 790)
    StorageLimitChecker.check(tenant.id)
    assert notice(tenant) == nil

    StorageUsage.add(tenant.id, 20)
    StorageLimitChecker.check(tenant.id)
    assert %{severity: :warning, message: message, link: link} = notice(tenant)
    assert message =~ "80 %"
    assert link == "/tenants/#{tenant.id}?tenants_tab=storage"

    StorageUsage.add(tenant.id, 185)
    StorageLimitChecker.check(tenant.id)
    assert %{severity: :error, message: message} = notice(tenant)
    assert message =~ "large bodies cut short"

    StorageUsage.release(tenant.id, 900)
    StorageLimitChecker.check(tenant.id)
    assert notice(tenant) == nil
  end

  test "no limit is never near", %{tenant: tenant} do
    ScopedEnv.put_test_override(:storage_limits, recorded_files_max_bytes: 0)
    StorageUsage.add(tenant.id, 10_000_000)

    assert %{level: :ok, percent: nil, limit: 0} =
             Enum.find(StorageReport.usage(tenant.id), &(&1.kind == :recorded_files))
  end
end
