defmodule AlterneraProxy.Accounts.TenantStoreSettingsTest do
  @moduledoc """
  The `store` tenant settings group (spec 062): the update action, nil as
  the default through `Settings.store_settings/1`, the constraints, and the
  export section.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.Settings
  alias AlterneraProxy.SettingsCache

  @defaults %{
    default_ttl_seconds: 300,
    max_entries: 10_000,
    max_value_bytes: 1_048_576,
    tenant_max_bytes: 67_108_864,
    tenant_max_entries: 100_000,
    cache_max_body_bytes: 52_428_800,
    cache_spill_threshold_bytes: 262_144,
    cache_wait_ms: 5_000
  }

  setup do
    {:ok, tenant: AlterneraProxy.TestHelpers.create_tenant()}
  end

  defp update_store(tenant, params) do
    tenant
    |> Ash.Changeset.for_update(:update_store, params)
    |> Ash.update(authorize?: false)
  end

  defp refresh(tenant) do
    fresh = Ash.get!(Tenant, tenant.id, authorize?: false)
    SettingsCache.update_tenant_settings_sync(tenant.id, fresh)
    fresh
  end

  test "the group is registered with its action" do
    assert {:store, :update_store, fields} =
             List.keyfind(Tenant.settings_field_groups(), :store, 0)

    assert length(fields) == 8
    assert :cache_wait_ms in fields
  end

  test "nil and no tenant give the defaults", %{tenant: tenant} do
    assert Settings.store_settings(nil) == @defaults
    assert Settings.store_settings(tenant.id) == @defaults
  end

  test "own values win, the rest stay default", %{tenant: tenant} do
    {:ok, _} =
      update_store(tenant, %{
        store_default_ttl_seconds: 0,
        store_tenant_max_bytes: 4_294_967_296,
        cache_wait_ms: 0
      })

    refresh(tenant)
    settings = Settings.store_settings(tenant.id)

    assert settings.default_ttl_seconds == 0
    assert settings.tenant_max_bytes == 4_294_967_296
    assert settings.cache_wait_ms == 0
    assert settings.max_entries == 10_000
  end

  test "setting a value back to nil restores the default", %{tenant: tenant} do
    {:ok, updated} = update_store(tenant, %{store_max_entries: 5})
    refresh(tenant)
    assert Settings.store_settings(tenant.id).max_entries == 5

    {:ok, _} = update_store(updated, %{store_max_entries: nil})
    refresh(tenant)
    assert Settings.store_settings(tenant.id).max_entries == 10_000
  end

  test "values outside the range are refused", %{tenant: tenant} do
    for {field, value} <- [
          store_default_ttl_seconds: 31_536_001,
          store_default_ttl_seconds: -1,
          store_max_entries: 0,
          store_max_entries: 1_000_001,
          store_max_value_bytes: 1_023,
          store_max_value_bytes: 16_777_217,
          store_tenant_max_bytes: 1_048_575,
          store_tenant_max_bytes: 4_294_967_297,
          store_tenant_max_entries: 0,
          cache_max_body_bytes: 2_147_483_649,
          cache_spill_threshold_bytes: 16_777_217,
          cache_wait_ms: 60_001
        ] do
      assert {:error, %Ash.Error.Invalid{}} = update_store(tenant, %{field => value}),
             "#{field}=#{value} should be refused"
    end
  end

  test "the range limits themselves are accepted", %{tenant: tenant} do
    assert {:ok, _} =
             update_store(tenant, %{
               store_default_ttl_seconds: 31_536_000,
               store_max_entries: 1,
               store_max_value_bytes: 1_024,
               store_tenant_max_bytes: 1_048_576,
               store_tenant_max_entries: 10_000_000,
               cache_max_body_bytes: 0,
               cache_spill_threshold_bytes: 0,
               cache_wait_ms: 60_000
             })
  end

  test "the export carries a store section", %{tenant: tenant} do
    {:ok, _} = update_store(tenant, %{store_max_entries: 77})
    export = Exporter.export_settings(refresh(tenant))

    assert %{"store" => %{"store_max_entries" => 77, "cache_wait_ms" => nil}} = export
  end
end
