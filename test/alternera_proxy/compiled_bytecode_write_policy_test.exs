defmodule AlterneraProxy.CompiledBytecodeWritePolicyTest do
  @moduledoc """
  `CompiledModule` and `CompiledTestModule` hold BEAM bytecode the node later
  loads and runs, so only the system actor (the compilers) may write a row.
  A tenant role, even `tenant_admin`, is refused on `:create`.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.CompiledModule
  alias AlterneraProxy.SystemActor
  alias AlterneraProxy.Testing.CompiledTestModule

  setup do
    tenant = create_tenant()

    admin = create_user()
    create_membership(admin, tenant, "tenant_admin")

    test_admin = create_user()
    create_membership(test_admin, tenant, "test_admin")

    %{tenant: tenant, admin: admin, test_admin: test_admin}
  end

  defp module_attrs(tenant) do
    %{
      tenant_id: tenant.id,
      module_name: "Policy.Test.M#{System.unique_integer([:positive])}",
      version: System.unique_integer([:positive]),
      beam_bytecode: <<1, 2, 3>>
    }
  end

  defp create_pipelines_module(tenant, actor) do
    CompiledModule
    |> Ash.Changeset.for_create(:create, module_attrs(tenant), actor: actor, tenant: tenant.id)
    |> Ash.create()
  end

  defp create_test_module(tenant, actor) do
    attrs = Map.put(module_attrs(tenant), :test_type, :mock)

    CompiledTestModule
    |> Ash.Changeset.for_create(:create, attrs, actor: actor, tenant: tenant.id)
    |> Ash.create()
  end

  test "a tenant_admin cannot create a CompiledModule", %{tenant: tenant, admin: admin} do
    assert {:error, %Ash.Error.Forbidden{}} = create_pipelines_module(tenant, admin)
  end

  test "a tenant_admin cannot create a CompiledTestModule", %{tenant: tenant, admin: admin} do
    assert {:error, %Ash.Error.Forbidden{}} = create_test_module(tenant, admin)
  end

  test "a test_admin cannot create a CompiledTestModule", %{
    tenant: tenant,
    test_admin: test_admin
  } do
    assert {:error, %Ash.Error.Forbidden{}} = create_test_module(tenant, test_admin)
  end

  test "the system actor can create both", %{tenant: tenant} do
    assert {:ok, _} = create_pipelines_module(tenant, SystemActor.new())
    assert {:ok, _} = create_test_module(tenant, SystemActor.new())
  end
end
