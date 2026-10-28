defmodule AlterneraProxy.Pipelines.UniqueNameTest do
  @moduledoc """
  A pipeline's name is unique within its tenant (the
  `unique_name_per_tenant` identity): a second pipeline with a name the
  tenant already uses is refused, on create and on rename, while another
  tenant may use the same name.
  """
  use AlterneraProxy.DataCase, async: true

  require Ash.Query

  alias AlterneraProxy.Pipelines.Pipeline

  setup do
    {:ok, tenant_id: AlterneraProxy.TestHelpers.create_tenant().id}
  end

  defp create_named(tenant_id, name) do
    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant_id,
      name: name,
      host_pattern: "api.example.com"
    })
    |> Ash.create(authorize?: false, tenant: tenant_id)
  end

  # Refused as a field error on `name`, from the identity's index.
  defp refused?({:error, %Ash.Error.Invalid{errors: errors}}),
    do: Enum.any?(errors, &match?(%{field: :name}, &1))

  defp refused?(_result), do: false

  test "a second pipeline with the same name in the same tenant is refused", %{
    tenant_id: tenant_id
  } do
    assert {:ok, _} = create_named(tenant_id, "Checkout")
    assert refused?(create_named(tenant_id, "Checkout"))

    assert {:ok, [_]} =
             Pipeline
             |> Ash.Query.filter(name == "Checkout")
             |> Ash.read(authorize?: false, tenant: tenant_id)
  end

  test "renaming a pipeline to a name the tenant uses is refused", %{tenant_id: tenant_id} do
    assert {:ok, _} = create_named(tenant_id, "Checkout")
    assert {:ok, other} = create_named(tenant_id, "Search")

    result =
      other
      |> Ash.Changeset.for_update(:update, %{name: "Checkout"})
      |> Ash.update(authorize?: false, tenant: tenant_id)

    assert refused?(result)

    assert {:ok, %{name: "Search"}} =
             Ash.get(Pipeline, other.id, authorize?: false, tenant: tenant_id)
  end

  test "another tenant may use the same name", %{tenant_id: tenant_id} do
    other_tenant_id = AlterneraProxy.TestHelpers.create_tenant().id

    assert {:ok, _} = create_named(tenant_id, "Checkout")
    assert {:ok, _} = create_named(other_tenant_id, "Checkout")
  end
end
