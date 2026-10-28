defmodule AlterneraProxy.ExportImport.ImportModePreviewTest do
  @moduledoc """
  The preview was mode-blind: it compared only the fields the document states
  and called an unstated one "no change". That is true of a merge, but
  `create_only` skips a matching record outright and `overwrite_all` resets
  every unstated field and clears absent bodies — so the page marked a test
  green and unchanged on its way to losing its description and its body.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ExportImport.{Exporter, Importer}
  alias AlterneraProxy.Testing.Test, as: TestResource

  setup do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id, is_super_admin: true})

    {:ok, existing} =
      TestResource
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Kept",
          type: :mock,
          status_code: 200,
          description: "Why this test exists",
          response_text_body: ~s({"hello": "world"})
        },
        tenant: tenant.id,
        actor: user
      )
      |> Ash.create(tenant: tenant.id)

    # States the name and nothing else that the record carries.
    silent =
      Exporter.to_yaml(%{
        "format_version" => 1,
        "resource_type" => "test",
        "id" => existing.id,
        "name" => "Kept",
        "type" => "mock",
        "response" => %{"status_code" => 200}
      })

    %{tenant: tenant, existing: existing, silent: silent}
  end

  test "create_only previews a matching record as skipped, not updated", %{
    tenant: tenant,
    silent: silent
  } do
    assert {:ok, preview} = Importer.validate(silent, tenant.id, mode: :create_only)

    assert preview.mode == :create_only
    assert preview.summary.tests.skip == 1
    assert preview.summary.tests.update == 0
    assert preview.changes == []
  end

  test "update_existing leaves an unstated field alone and says so", %{
    tenant: tenant,
    silent: silent
  } do
    assert {:ok, preview} = Importer.validate(silent, tenant.id, mode: :update_existing)

    assert preview.summary.tests.skip == 1
    assert preview.changes == []
  end

  test "overwrite_all shows the description and body it is about to clear", %{
    tenant: tenant,
    silent: silent
  } do
    assert {:ok, preview} = Importer.validate(silent, tenant.id, mode: :overwrite_all)

    assert preview.summary.tests.update == 1
    assert [%{diff: diff}] = preview.changes
    assert %{from: "Why this test exists", to: nil} = diff["description"]
    assert %{from: ~s({"hello": "world"}), to: nil} = diff["body"]
  end

  test "what overwrite_all previews is what it writes", %{
    tenant: tenant,
    existing: existing,
    silent: silent
  } do
    assert {:ok, %{tests: %{updated: 1}}} =
             Importer.apply_import(silent, tenant.id, :overwrite_all)

    reloaded = Ash.get!(TestResource, existing.id, authorize?: false, tenant: tenant.id)

    assert reloaded.description == nil
    assert reloaded.response_text_body == nil
  end
end
