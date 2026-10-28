defmodule AlterneraProxy.Mcp.ProxyUserPipelinesGrantToolsTest do
  @moduledoc """
  The `pipelines_may_act_as` grant through the proxy-user MCP tools.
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

  test "create defaults to false and can grant", %{tenant: tenant, actor: actor} do
    assert {:ok, %{pipelines_may_act_as: false}} =
             run(:create_proxy_user, %{display_name: "plain"}, tenant, actor)

    assert {:ok, %{pipelines_may_act_as: true}} =
             run(
               :create_proxy_user,
               %{display_name: "granted", pipelines_may_act_as: true},
               tenant,
               actor
             )
  end

  test "update grants, leaves it alone when omitted, and revokes", %{
    tenant: tenant,
    actor: actor
  } do
    stored = create_proxy_user(tenant, %{})

    assert {:ok, %{pipelines_may_act_as: true}} =
             run(
               :update_proxy_user,
               %{proxy_user_id: stored.id, pipelines_may_act_as: true},
               tenant,
               actor
             )

    assert {:ok, %{pipelines_may_act_as: true, display_name: "renamed"}} =
             run(
               :update_proxy_user,
               %{proxy_user_id: stored.id, display_name: "renamed"},
               tenant,
               actor
             )

    assert {:ok, %{pipelines_may_act_as: false}} =
             run(
               :update_proxy_user,
               %{proxy_user_id: stored.id, pipelines_may_act_as: false},
               tenant,
               actor
             )
  end

  test "a test admin's key cannot change it", %{tenant: tenant} do
    tester = TestHelpers.member_with_key(tenant, :test_admin)
    stored = create_proxy_user(tenant, %{})

    assert {:error, _} =
             run(
               :update_proxy_user,
               %{proxy_user_id: stored.id, pipelines_may_act_as: true},
               tenant,
               tester
             )
  end

  test "list reports the field", %{tenant: tenant, actor: actor} do
    on = create_proxy_user(tenant, %{display_name: "on", pipelines_may_act_as: true})
    off = create_proxy_user(tenant, %{display_name: "off"})

    assert {:ok, %{proxy_users: users}} = run(:list_proxy_users, %{}, tenant, actor)
    by_id = Map.new(users, &{&1.id, &1})
    assert by_id[on.id].pipelines_may_act_as == true
    assert by_id[off.id].pipelines_may_act_as == false
  end
end
