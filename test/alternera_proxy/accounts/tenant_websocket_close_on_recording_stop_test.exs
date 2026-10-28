defmodule AlterneraProxy.Accounts.TenantWebsocketCloseOnRecordingStopTest do
  @moduledoc """
  `websocket_close_on_recording_stop` (H1-6 of `docs/PROXY_SECURITY_REVIEW.md`):
  off by default, settable through the recording action and the MCP tool, and
  read through `Settings.get_websocket_close_on_recording_stop/1`.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Mcp.SettingsTools
  alias AlterneraProxy.Settings
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.TestHelpers

  setup do
    {:ok, tenant: TestHelpers.create_tenant()}
  end

  defp refresh_cache(tenant) do
    :ok = SettingsCache.invalidate_tenant_sync(tenant.id)
    fresh = Ash.get!(Tenant, tenant.id, authorize?: false)
    SettingsCache.update_tenant_settings_sync(tenant.id, fresh)
    fresh
  end

  test "defaults to false", %{tenant: tenant} do
    assert tenant.websocket_close_on_recording_stop == false
    refresh_cache(tenant)
    assert Settings.get_websocket_close_on_recording_stop(tenant.id) == false
  end

  test "a nil tenant reads false" do
    assert Settings.get_websocket_close_on_recording_stop(nil) == false
  end

  test "set to true through the recording action and read through the getter", %{
    tenant: tenant
  } do
    assert {:ok, updated} =
             tenant
             |> Ash.Changeset.for_update(:update_recording, %{
               websocket_close_on_recording_stop: true
             })
             |> Ash.update(authorize?: false)

    assert updated.websocket_close_on_recording_stop == true
    refresh_cache(tenant)
    assert Settings.get_websocket_close_on_recording_stop(tenant.id) == true
  end

  test "the MCP recording tool sets it", %{tenant: tenant} do
    actor = TestHelpers.member_with_key(tenant, :tenant_admin)

    assert {:ok, _} =
             SettingsTools
             |> Ash.ActionInput.for_action(
               :update_tenant_recording,
               %{websocket_close_on_recording_stop: true},
               actor: actor,
               tenant: tenant.id
             )
             |> Ash.run_action()

    assert Ash.get!(Tenant, tenant.id, authorize?: false).websocket_close_on_recording_stop ==
             true
  end
end
