defmodule Alternera.Mcp.ClientRelayClientAddressToolsTest do
  @moduledoc """
  The `relay_client_address` permission through the client MCP tools.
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

  test "create defaults to false and reports the field", %{tenant: tenant, actor: actor} do
    assert {:ok, user} = run(:create_client, %{display_name: "plain"}, tenant, actor)
    assert user.relay_client_address == false
  end

  test "create can opt the user in", %{tenant: tenant, actor: actor} do
    args = %{display_name: "ctl", relay_client_address: true}
    assert {:ok, user} = run(:create_client, args, tenant, actor)
    assert user.relay_client_address == true
  end

  test "update sets and clears the flag, and omitting it leaves it alone", %{
    tenant: tenant,
    actor: actor
  } do
    stored = create_client(tenant, %{})

    assert {:ok, %{relay_client_address: true}} =
             run(
               :update_client,
               %{client_id: stored.id, relay_client_address: true},
               tenant,
               actor
             )

    assert {:ok, %{relay_client_address: true, display_name: "renamed"}} =
             run(
               :update_client,
               %{client_id: stored.id, display_name: "renamed"},
               tenant,
               actor
             )

    assert {:ok, %{relay_client_address: false}} =
             run(
               :update_client,
               %{client_id: stored.id, relay_client_address: false},
               tenant,
               actor
             )
  end

  test "list reports the field", %{tenant: tenant, actor: actor} do
    on = create_client(tenant, %{display_name: "on", relay_client_address: true})
    off = create_client(tenant, %{display_name: "off"})

    assert {:ok, %{clients: users}} = run(:list_clients, %{}, tenant, actor)
    by_id = Map.new(users, &{&1.id, &1})
    assert by_id[on.id].relay_client_address == true
    assert by_id[off.id].relay_client_address == false
  end
end
