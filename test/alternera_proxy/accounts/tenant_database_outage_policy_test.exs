defmodule AlterneraProxy.Accounts.TenantDatabaseOutagePolicyTest do
  @moduledoc """
  `database_outage_policy`: hold by default, one of hold, pass or refuse,
  settable through the recording action, the `:update` action and the MCP
  recording tool, and carried by a settings export.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.Mcp.SettingsTools
  alias AlterneraProxy.TestHelpers

  setup do
    {:ok, tenant: TestHelpers.create_tenant()}
  end

  test "defaults to hold", %{tenant: tenant} do
    assert tenant.database_outage_policy == :hold
    assert :database_outage_policy in Tenant.settings_fields()
  end

  test "set through the recording action", %{tenant: tenant} do
    for policy <- [:pass, :refuse, :hold] do
      assert {:ok, updated} =
               tenant
               |> Ash.Changeset.for_update(:update_recording, %{database_outage_policy: policy})
               |> Ash.update(authorize?: false)

      assert updated.database_outage_policy == policy
    end
  end

  test "set through the general update action from a string", %{tenant: tenant} do
    assert {:ok, updated} =
             Tenant.update(tenant, %{database_outage_policy: "refuse"}, authorize?: false)

    assert updated.database_outage_policy == :refuse
  end

  test "refuses a value outside the three and nil", %{tenant: tenant} do
    assert {:error, %Ash.Error.Invalid{}} =
             tenant
             |> Ash.Changeset.for_update(:update_recording, %{database_outage_policy: :drop})
             |> Ash.update(authorize?: false)

    assert {:error, %Ash.Error.Invalid{}} =
             tenant
             |> Ash.Changeset.for_update(:update_recording, %{database_outage_policy: nil})
             |> Ash.update(authorize?: false)
  end

  test "the MCP recording tool sets it", %{tenant: tenant} do
    actor = TestHelpers.member_with_key(tenant, :tenant_admin)

    assert {:ok, _} =
             SettingsTools
             |> Ash.ActionInput.for_action(
               :update_tenant_recording,
               %{database_outage_policy: :pass},
               actor: actor,
               tenant: tenant.id
             )
             |> Ash.run_action()

    assert Ash.get!(Tenant, tenant.id, authorize?: false).database_outage_policy == :pass
  end

  test "the MCP recording tool refuses a value outside the three", %{tenant: tenant} do
    actor = TestHelpers.member_with_key(tenant, :tenant_admin)

    assert {:error, _} =
             SettingsTools
             |> Ash.ActionInput.for_action(
               :update_tenant_recording,
               %{database_outage_policy: :drop},
               actor: actor,
               tenant: tenant.id
             )
             |> Ash.run_action()

    assert Ash.get!(Tenant, tenant.id, authorize?: false).database_outage_policy == :hold
  end

  test "a settings export carries it as a string", %{tenant: tenant} do
    {:ok, tenant} =
      tenant
      |> Ash.Changeset.for_update(:update_recording, %{database_outage_policy: :refuse})
      |> Ash.update(authorize?: false)

    assert Exporter.export_settings(tenant)["recording"]["database_outage_policy"] == "refuse"
  end
end
