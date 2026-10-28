defmodule AlterneraProxy.Testing.AnswerOverPipelineTest do
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ExportImport.{Exporter, Importer}
  alias AlterneraProxy.Testing.Test, as: TestResource

  setup do
    tenant = create_tenant(%{name: "Answer over pipeline"})
    user = create_user(%{current_tenant_id: tenant.id, is_super_admin: true})
    %{tenant: tenant, user: user}
  end

  test "defaults to false", %{tenant: tenant, user: user} do
    assert {:ok, test} = create(tenant, user, %{})
    assert test.answer_over_pipeline == false
  end

  test "a mock may answer over a pipeline", %{tenant: tenant, user: user} do
    assert {:ok, test} = create(tenant, user, %{answer_over_pipeline: true})
    assert test.answer_over_pipeline == true
  end

  test "a spy is refused", %{tenant: tenant, user: user} do
    assert {:error, %Ash.Error.Invalid{} = error} =
             create(tenant, user, %{type: :spy, answer_over_pipeline: true})

    assert Exception.message(error) =~ "only a mock can answer requests a pipeline answers itself"
  end

  test "turning a mock that carries it into a spy is refused", %{tenant: tenant, user: user} do
    {:ok, test} = create(tenant, user, %{answer_over_pipeline: true})

    assert {:error, %Ash.Error.Invalid{}} =
             test
             |> Ash.Changeset.for_update(:update, %{type: :spy}, tenant: tenant.id, actor: user)
             |> Ash.update()
  end

  test "export → import keeps it, and an older file without the key reads as false", %{
    tenant: tenant,
    user: user
  } do
    {:ok, original} = create(tenant, user, %{name: "Over", answer_over_pipeline: true})

    exported = Exporter.export_test(original)
    assert exported["response"]["answer_over_pipeline"] == true

    target = create_tenant(%{name: "Answer over pipeline target"})

    assert {:ok, %{tests: %{created: 1}}} =
             Importer.apply_import(Exporter.to_yaml(exported), target.id, :create_only)

    older =
      exported
      |> Map.update!("response", &Map.delete(&1, "answer_over_pipeline"))
      |> Map.put("name", "Older")

    assert {:ok, %{tests: %{created: 1}}} =
             Importer.apply_import(Exporter.to_yaml(older), target.id, :create_only)

    imported = TestResource |> Ash.read!(authorize?: false, tenant: target.id)
    assert Enum.find(imported, &(&1.name == "Over")).answer_over_pipeline == true
    assert Enum.find(imported, &(&1.name == "Older")).answer_over_pipeline == false
  end

  test "an export of a test without it carries no key", %{tenant: tenant, user: user} do
    {:ok, test} = create(tenant, user, %{})
    refute Map.has_key?(Exporter.export_test(test)["response"], "answer_over_pipeline")
  end

  defp create(tenant, user, attrs) do
    defaults = %{
      tenant_id: tenant.id,
      name: "Test #{System.unique_integer([:positive])}",
      type: :mock,
      status_code: 200
    }

    TestResource
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs),
      tenant: tenant.id,
      actor: user
    )
    |> Ash.create(tenant: tenant.id)
  end
end
