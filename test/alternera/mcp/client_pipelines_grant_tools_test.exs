defmodule Alternera.Mcp.ClientPipelinesGrantToolsTest do
  @moduledoc """
  The `pipelines_may_act_as` grant through the client MCP tools.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers, only: [create_tenant: 1, create_client: 2]

  alias Alternera.Mcp.AdminTools
  alias Alternera.TestHelpers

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
             run(:create_client, %{display_name: "plain"}, tenant, actor)

    assert {:ok, %{pipelines_may_act_as: true}} =
             run(
               :create_client,
               %{display_name: "granted", pipelines_may_act_as: true},
               tenant,
               actor
             )
  end

  test "update grants, leaves it alone when omitted, and revokes", %{
    tenant: tenant,
    actor: actor
  } do
    stored = create_client(tenant, %{})

    assert {:ok, %{pipelines_may_act_as: true}} =
             run(
               :update_client,
               %{client_id: stored.id, pipelines_may_act_as: true},
               tenant,
               actor
             )

    assert {:ok, %{pipelines_may_act_as: true, display_name: "renamed"}} =
             run(
               :update_client,
               %{client_id: stored.id, display_name: "renamed"},
               tenant,
               actor
             )

    assert {:ok, %{pipelines_may_act_as: false}} =
             run(
               :update_client,
               %{client_id: stored.id, pipelines_may_act_as: false},
               tenant,
               actor
             )
  end

  test "a test admin's key cannot change it", %{tenant: tenant} do
    tester = TestHelpers.member_with_key(tenant, :test_admin)
    stored = create_client(tenant, %{})

    assert {:error, _} =
             run(
               :update_client,
               %{client_id: stored.id, pipelines_may_act_as: true},
               tenant,
               tester
             )
  end

  test "list reports the field", %{tenant: tenant, actor: actor} do
    on = create_client(tenant, %{display_name: "on", pipelines_may_act_as: true})
    off = create_client(tenant, %{display_name: "off"})

    assert {:ok, %{clients: users}} = run(:list_clients, %{}, tenant, actor)
    by_id = Map.new(users, &{&1.id, &1})
    assert by_id[on.id].pipelines_may_act_as == true
    assert by_id[off.id].pipelines_may_act_as == false
  end
end
