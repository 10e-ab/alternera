defmodule AlterneraProxy.ExportImport.OldShapeRefusalTest do
  @moduledoc """
  Routing rules were replaced by pipelines without a compatibility layer, so
  an export written before that change is refused with a message that says
  why, in the preview and on apply, rather than read as an unknown document
  or imported as nothing.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ExportImport.{Exporter, Importer}

  @refusal "Routing rules were replaced by pipelines; this export predates that change and cannot be imported."

  setup do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id, is_super_admin: true})
    %{tenant: tenant, user: user}
  end

  describe "a single routing_rule document" do
    setup do
      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "routing_rule",
          "name" => "Old Rule",
          "host_pattern" => "api.example.com"
        })

      %{yaml: yaml}
    end

    test "the preview names the change", %{tenant: tenant, yaml: yaml} do
      assert {:ok, preview} = Importer.validate(yaml, tenant.id)
      refute preview.valid
      assert @refusal in preview.errors
    end

    test "apply refuses it", %{tenant: tenant, user: user, yaml: yaml} do
      assert {:error, errors} = Importer.apply_import(yaml, tenant.id, :create_only, actor: user)
      assert @refusal in errors
    end
  end

  describe "an archive with a rules/ entry" do
    setup do
      {:ok, {_name, zip}} =
        :zip.create(
          ~c"old-export.zip",
          [
            {~c"meta.yaml", "format_version: 1\nresource_counts:\n  tests: 0\n  rules: 1\n"},
            {~c"rules/old-rule.yaml",
             "format_version: 1\nresource_type: routing_rule\nname: Old Rule\nhost_pattern: api.example.com\n"}
          ],
          [:memory]
        )

      %{zip: zip}
    end

    test "the preview names the change", %{tenant: tenant, zip: zip} do
      assert {:ok, preview} = Importer.validate(zip, tenant.id)
      refute preview.valid
      assert @refusal in preview.errors
    end

    test "apply refuses it", %{tenant: tenant, user: user, zip: zip} do
      assert {:error, errors} = Importer.apply_import(zip, tenant.id, :create_only, actor: user)
      assert @refusal in errors
    end
  end
end
