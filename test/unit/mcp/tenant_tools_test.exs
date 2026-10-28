defmodule AlterneraProxy.Mcp.TenantToolsTest do
  @moduledoc "MCP delete_tenant inherits the Tenant :destroy rules."
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers
  import AlterneraProxy.TenantDeletionFixtures

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Mcp.CertificateTools

  setup do
    enable_super_admin_bypass!()
    :ok
  end

  # The policy reads the API-key role from actor metadata; the Tenant policy
  # needs a real super-admin user — so the actor is both.
  defp actor(role, attrs \\ %{}) do
    user = create_user(attrs)
    %{user | __metadata__: Map.put(user.__metadata__ || %{}, :api_key, %{role: role})}
  end

  defp run(args, actor) do
    CertificateTools
    |> Ash.ActionInput.for_action(:delete_tenant, args, actor: actor)
    |> Ash.run_action()
  end

  test "refuses with the blocker list" do
    tenant = create_tenant()
    seed_blocker!(:variables, tenant.id)

    assert {:error, error} =
             run(%{tenant_id: tenant.id}, actor(:super_admin, %{is_super_admin: true}))

    # Ash.run_action wraps the tool's {:error, string} in an Ash.Error.Unknown;
    # the string itself is what the MCP client sees.
    assert %Ash.Error.Unknown{errors: [%{error: message}]} = error
    # Every MCP tool renders errors through AlterneraProxy.ErrorMessage.detailed/1,
    # which keeps each error's code so a client can branch on it.
    assert message =~ "Failed to delete tenant: tenant_has_dependents: Tenant cannot be deleted"
    assert message =~ "still enabled"
    assert message =~ "1 variable"
    refute message =~ "Bread Crumbs"
    assert {:ok, _} = Ash.get(Tenant, tenant.id, authorize?: false)
  end

  test "deletes a disabled, emptied tenant" do
    tenant = create_tenant() |> disable!()

    assert {:ok, %{deleted: true, tenant_id: id}} =
             run(%{tenant_id: tenant.id}, actor(:super_admin, %{is_super_admin: true}))

    assert id == tenant.id
    assert {:error, _} = Ash.get(Tenant, tenant.id, authorize?: false)
  end

  test "non-super-admin keys are forbidden" do
    tenant = create_tenant() |> disable!()
    assert {:error, %Ash.Error.Forbidden{}} = run(%{tenant_id: tenant.id}, actor(:tenant_admin))
    assert {:ok, _} = Ash.get(Tenant, tenant.id, authorize?: false)
  end
end
