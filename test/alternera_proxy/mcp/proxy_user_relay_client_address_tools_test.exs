defmodule AlterneraProxy.Mcp.ProxyUserRelayClientAddressToolsTest do
  @moduledoc """
  The `relay_client_address` permission through the proxy-user MCP tools.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers, only: [create_tenant: 1, create_proxy_user: 2]

  alias AlterneraProxy.Mcp.AdminTools
  alias AlterneraProxy.TestHelpers

  setup do
    tenant = create_tenant(%{})
    {:ok, tenant: tenant, actor: TestHelpers.member_with_key(tenant, :tenant_admin)}
  end

  defp run(action, args, tenant, actor) do
    AdminTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
  end

  test "create defaults to false and reports the field", %{tenant: tenant, actor: actor} do
    assert {:ok, user} = run(:create_proxy_user, %{display_name: "plain"}, tenant, actor)
    assert user.relay_client_address == false
  end

  test "create can opt the user in", %{tenant: tenant, actor: actor} do
    args = %{display_name: "ctl", relay_client_address: true}
    assert {:ok, user} = run(:create_proxy_user, args, tenant, actor)
    assert user.relay_client_address == true
  end

  test "update sets and clears the flag, and omitting it leaves it alone", %{
    tenant: tenant,
    actor: actor
  } do
    stored = create_proxy_user(tenant, %{})

    assert {:ok, %{relay_client_address: true}} =
             run(
               :update_proxy_user,
               %{proxy_user_id: stored.id, relay_client_address: true},
               tenant,
               actor
             )

    assert {:ok, %{relay_client_address: true, display_name: "renamed"}} =
             run(
               :update_proxy_user,
               %{proxy_user_id: stored.id, display_name: "renamed"},
               tenant,
               actor
             )

    assert {:ok, %{relay_client_address: false}} =
             run(
               :update_proxy_user,
               %{proxy_user_id: stored.id, relay_client_address: false},
               tenant,
               actor
             )
  end

  test "list reports the field", %{tenant: tenant, actor: actor} do
    on = create_proxy_user(tenant, %{display_name: "on", relay_client_address: true})
    off = create_proxy_user(tenant, %{display_name: "off"})

    assert {:ok, %{proxy_users: users}} = run(:list_proxy_users, %{}, tenant, actor)
    by_id = Map.new(users, &{&1.id, &1})
    assert by_id[on.id].relay_client_address == true
    assert by_id[off.id].relay_client_address == false
  end
end
