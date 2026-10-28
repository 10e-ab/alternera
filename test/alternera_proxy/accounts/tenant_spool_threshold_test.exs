defmodule AlterneraProxy.Accounts.TenantSpoolThresholdTest do
  @moduledoc """
  `spool_threshold_bytes`: above it, a body a pipeline holds is written to
  the body storage directory while the steps run (`Proxy.BodySpool`).
  1 MiB by default, at least 64 KiB, at most 1 GiB.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Proxy.BodySpool
  alias AlterneraProxy.Proxy.ExchangeMetadata
  alias AlterneraProxy.Settings
  alias AlterneraProxy.Settings.Defaults
  alias AlterneraProxy.SettingsCache

  setup do
    {:ok, tenant} =
      Tenant
      |> Ash.Changeset.for_create(:create, %{
        name: "Spool Threshold #{System.unique_integer([:positive])}"
      })
      |> Ash.create(authorize?: false)

    {:ok, tenant: tenant}
  end

  defp save(tenant, attrs) do
    tenant
    |> Ash.Changeset.for_update(:update_protocol, attrs)
    |> Ash.update(authorize?: false)
  end

  defp reload_cache(tenant) do
    :ok = SettingsCache.invalidate_tenant_sync(tenant.id)
    fresh = Ash.get!(Tenant, tenant.id, authorize?: false)
    SettingsCache.update_tenant_settings_sync(tenant.id, fresh)
  end

  test "defaults to 1 MiB", %{tenant: tenant} do
    assert tenant.spool_threshold_bytes == 1_048_576
    assert Defaults.spool_threshold_bytes() == 1_048_576
    assert Defaults.spool_threshold_min_bytes() == 65_536
    reload_cache(tenant)
    assert Settings.get_spool_threshold_bytes(tenant.id) == 1_048_576
  end

  test "is set through update_protocol and read through Settings", %{tenant: tenant} do
    assert {:ok, saved} = save(tenant, %{spool_threshold_bytes: 131_072})
    assert saved.spool_threshold_bytes == 131_072
    reload_cache(tenant)
    assert Settings.get_spool_threshold_bytes(tenant.id) == 131_072
  end

  test "below 64 KiB is refused on that field", %{tenant: tenant} do
    assert {:error, error} = save(tenant, %{spool_threshold_bytes: 65_535})
    assert Enum.any?(error.errors, &(Map.get(&1, :field) == :spool_threshold_bytes))
    assert {:ok, _} = save(tenant, %{spool_threshold_bytes: 65_536})
  end

  test "above 1 GiB is refused on that field", %{tenant: tenant} do
    assert Defaults.spool_threshold_max_bytes() == 1_073_741_824
    assert {:error, error} = save(tenant, %{spool_threshold_bytes: 1_073_741_825})
    assert Enum.any?(error.errors, &(Map.get(&1, :field) == :spool_threshold_bytes))
    assert {:ok, _} = save(tenant, %{spool_threshold_bytes: 1_073_741_824})
  end

  test "an unknown tenant reads the default" do
    assert Settings.get_spool_threshold_bytes(Ecto.UUID.generate()) == 1_048_576
  end

  describe "BodySpool.threshold/2" do
    test "a Configuration step's override wins over the tenant's", %{tenant: tenant} do
      {:ok, _} = save(tenant, %{spool_threshold_bytes: 131_072})
      reload_cache(tenant)

      configured = %ExchangeMetadata{directives: %{spool_threshold_bytes: 262_144}}
      assert BodySpool.threshold(configured, tenant.id) == 262_144

      assert BodySpool.threshold(%ExchangeMetadata{}, tenant.id) == 131_072
      assert BodySpool.threshold(nil, tenant.id) == 131_072
    end
  end
end
