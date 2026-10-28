defmodule AlterneraProxy.Accounts.TenantAssistantDataAccessTest do
  @moduledoc """
  `assistant_data_access` (spec 057, D1): what the in-app assistant may read
  of a tenant's recorded traffic. It rides the masking settings group, so it
  is changed by `:update_masking` (tenant admin only), read through
  `Settings.get_assistant_data_access/1`, and round-trips through export and
  import. It is deliberately not licence-gated.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.ExportImport.{Exporter, Importer}
  alias AlterneraProxy.Settings
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxyWeb.UserDocs.Generated

  setup do
    tenant = create_tenant()
    admin = create_user(%{})
    create_membership(admin, tenant, "tenant_admin")
    %{tenant: tenant, admin: admin}
  end

  defp update_level(tenant, level, actor) do
    tenant
    |> Ash.Changeset.for_update(:update_masking, %{assistant_data_access: level}, actor: actor)
    |> Ash.update()
  end

  test "defaults to :config_only", %{tenant: tenant} do
    assert tenant.assistant_data_access == :config_only
  end

  test "update_masking accepts the three levels", %{tenant: tenant, admin: admin} do
    for level <- [:masked, :unmasked, :config_only] do
      assert {:ok, updated} = update_level(tenant, level, admin)
      assert updated.assistant_data_access == level
    end
  end

  test "update_masking refuses an unknown level", %{tenant: tenant, admin: admin} do
    assert {:error, %Ash.Error.Invalid{}} = update_level(tenant, :everything, admin)
  end

  test "only a tenant admin may change it", %{tenant: tenant} do
    for role <- ["log_viewer", "test_admin"] do
      member = create_user(%{})
      create_membership(member, tenant, role)

      assert {:error, %Ash.Error.Forbidden{}} = update_level(tenant, :masked, member)
    end
  end

  test "it is not licence-gated", %{tenant: tenant, admin: admin} do
    AlterneraProxy.Licensing.put_test_override(:features, %{
      masking_access: false,
      assistant: false
    })

    assert {:ok, %{assistant_data_access: :unmasked}} = update_level(tenant, :unmasked, admin)
  end

  test "Settings.get_assistant_data_access/1 reflects a change after a cache refresh", %{
    tenant: tenant,
    admin: admin
  } do
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    assert Settings.get_assistant_data_access(tenant.id) == :config_only

    {:ok, updated} = update_level(tenant, :masked, admin)
    SettingsCache.update_tenant_settings_sync(tenant.id, updated)

    assert Settings.get_assistant_data_access(tenant.id) == :masked
  end

  test "the export carries it in the masking block and the import restores it", %{admin: admin} do
    source = create_tenant()
    create_membership(admin, source, "tenant_admin")
    {:ok, source} = update_level(source, :masked, admin)

    export = Exporter.export_settings(source)
    assert export["masking"]["assistant_data_access"] == "masked"

    destination = create_tenant()

    assert {:ok, results} =
             Importer.apply_import(Exporter.to_yaml(export), destination.id, :update_existing)

    assert results.settings.failed == 0
    assert Ash.get!(Tenant, destination.id, authorize?: false).assistant_data_access == :masked
  end

  test "the generated settings reference lists the field with its description" do
    markdown = Generated.Settings.markdown()

    assert markdown =~ "assistant_data_access"
    assert markdown =~ "config_only (pipelines, tests and settings only"
  end
end
