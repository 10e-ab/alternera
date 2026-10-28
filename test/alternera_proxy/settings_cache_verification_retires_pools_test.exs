defmodule AlterneraProxy.SettingsCacheVerificationRetiresPoolsTest do
  @moduledoc """
  A change of a tenant's upstream verification retires its pooled upstream
  connections (TLS-7 in `docs/PROXY_SECURITY_REVIEW.md`).

  A pooled connection was verified, or not verified, under the rules in
  force when it was dialled. Turning verification on, or taking a host off
  the skip list, used to leave those connections in the pools, where they
  were reused for as long as traffic kept them warm. The settings cache sees
  every change of the two settings, on the node that saved it and, at its
  next reload, on every other node, so that is where the pools are retired.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers, only: [create_tenant: 0]

  alias AlterneraProxy.Proxy.PoolManager
  alias AlterneraProxy.SettingsCache

  defp save(tenant, attrs) do
    tenant =
      tenant
      |> Ash.Changeset.for_update(:update, attrs, authorize?: false)
      |> Ash.update!(authorize?: false)

    :ok = SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
  end

  setup do
    tenant = create_tenant()
    :ok = SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    %{tenant: tenant}
  end

  test "the first settings the cache sees for a tenant retire nothing", %{tenant: tenant} do
    assert PoolManager.generation(tenant.id) == 0
  end

  test "a change of the verification mode retires the tenant's pools", %{tenant: tenant} do
    tenant = save(tenant, %{ssl_verification_mode: :verify_none})
    assert PoolManager.generation(tenant.id) == 1

    save(tenant, %{ssl_verification_mode: :verify_peer})
    assert PoolManager.generation(tenant.id) == 2
  end

  test "a change of the skip list retires the tenant's pools", %{tenant: tenant} do
    tenant = save(tenant, %{ssl_skip_verification_hostnames: ["legacy.example.com"]})
    assert PoolManager.generation(tenant.id) == 1

    save(tenant, %{ssl_skip_verification_hostnames: []})
    assert PoolManager.generation(tenant.id) == 2
  end

  test "any other change leaves the pools alone", %{tenant: tenant} do
    save(tenant, %{name: "Renamed #{System.unique_integer([:positive])}"})
    assert PoolManager.generation(tenant.id) == 0
  end
end
