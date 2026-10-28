defmodule AlterneraProxy.Accounts.TenantScriptCacheMaxEntriesTest do
  @moduledoc """
  `script_cache_max_entries`: how many prepared Script states
  `Plugins.Script.Cache` keeps for a tenant. 256 by default, 1 to 2,048.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Settings
  alias AlterneraProxy.Settings.Defaults
  alias AlterneraProxy.SettingsCache

  setup do
    {:ok, tenant} =
      Tenant
      |> Ash.Changeset.for_create(:create, %{
        name: "Script Cache #{System.unique_integer([:positive])}"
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

  test "defaults to 256", %{tenant: tenant} do
    assert tenant.script_cache_max_entries == 256
    reload_cache(tenant)
    assert Settings.get_script_cache_max_entries(tenant.id) == 256
  end

  test "is set through update_protocol and read through Settings", %{tenant: tenant} do
    assert {:ok, saved} = save(tenant, %{script_cache_max_entries: 1_000})
    assert saved.script_cache_max_entries == 1_000
    reload_cache(tenant)
    assert Settings.get_script_cache_max_entries(tenant.id) == 1_000
  end

  test "0 and above 2,048 are refused on that field", %{tenant: tenant} do
    assert Defaults.script_cache_max_entries_ceiling() == 2_048

    for bad <- [0, 2_049] do
      assert {:error, error} = save(tenant, %{script_cache_max_entries: bad})
      assert Enum.any?(error.errors, &(Map.get(&1, :field) == :script_cache_max_entries))
    end

    assert {:ok, _} = save(tenant, %{script_cache_max_entries: 2_048})
  end

  test "an unknown tenant, and no tenant, read the default" do
    assert Settings.get_script_cache_max_entries(Ecto.UUID.generate()) == 256
    assert Settings.get_script_cache_max_entries(nil) == 256
  end
end
