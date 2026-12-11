defmodule Alternera.Accounts.ProxyUserUniqueDisplayNameTest do
  @moduledoc """
  A proxy user's display name is unique in its tenant (the
  `:unique_display_name` identity): an export names a step's proxy user by
  it and an import finds the user by it, so a second user of the same name
  is refused, on create and on rename. Another tenant may use the name.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Accounts.ProxyUser

  setup do
    tenant = create_tenant()
    %{tenant: tenant, billing: create_proxy_user(tenant, %{display_name: "billing-service"})}
  end

  defp create_named(tenant, name) do
    ProxyUser
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      display_name: name,
      auth_methods: [:ip],
      auth_match: :any
    })
    |> Ash.create(authorize?: false, tenant: tenant.id)
  end

  defp message(%{errors: errors}),
    do: Enum.map_join(errors, "; ", &Exception.message/1)

  test "a second user of the same name in the tenant is refused", %{tenant: tenant} do
    assert {:error, error} = create_named(tenant, "billing-service")
    assert message(error) =~ "another proxy user in this tenant already has this name"
    assert Enum.any?(error.errors, &(&1.field == :display_name))
  end

  test "renaming a user to a name in use is refused", %{tenant: tenant} do
    other = create_proxy_user(tenant, %{display_name: "orders-service"})

    assert {:error, error} =
             other
             |> Ash.Changeset.for_update(:update, %{display_name: "billing-service"})
             |> Ash.update(authorize?: false, tenant: tenant.id)

    assert message(error) =~ "already has this name"
  end

  test "another tenant may use the name" do
    assert {:ok, %{display_name: "billing-service"}} =
             create_named(create_tenant(), "billing-service")
  end

  test "the match is exact: another case is another name", %{tenant: tenant} do
    assert {:ok, _user} = create_named(tenant, "Billing-Service")
  end

  test "create_proxy_user over MCP says the name is taken, in words", %{tenant: tenant} do
    actor = member_with_key(tenant, :tenant_admin)

    assert {:error, error} =
             Alternera.Mcp.AdminTools
             |> Ash.ActionInput.for_action(
               :create_proxy_user,
               %{display_name: "billing-service"},
               actor: actor,
               tenant: tenant.id
             )
             |> Ash.run_action()

    text = Exception.message(error)
    assert text =~ "another proxy user in this tenant already has this name"
    refute text =~ "%Ash.Error"
  end
end
