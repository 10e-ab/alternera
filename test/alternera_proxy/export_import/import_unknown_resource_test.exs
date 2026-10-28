defmodule AlterneraProxy.ExportImport.ImportUnknownResourceTest do
  @moduledoc """
  A single-file import whose `resource_type` was unknown, or a YAML document
  that was not a mapping, imported as nothing and previewed as up to date.
  Both are now validation errors, and apply refuses them.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ExportImport.{Exporter, Importer}

  setup do
    %{tenant: create_tenant()}
  end

  test "an unknown resource_type is an error", %{tenant: tenant} do
    yaml = Exporter.to_yaml(%{"format_version" => 1, "resource_type" => "widget", "name" => "x"})

    assert {:ok, preview} = Importer.validate(yaml, tenant.id)
    assert preview.valid == false
    assert [error] = preview.errors
    assert error =~ ~s(Unknown resource_type "widget")

    assert {:error, [^error]} = Importer.apply_import(yaml, tenant.id, :create_only)
  end

  test "a document that is not a mapping is an error", %{tenant: tenant} do
    assert {:ok, preview} = Importer.validate("just a string", tenant.id)
    assert preview.valid == false
    assert [error] = preview.errors
    assert error =~ "Unrecognised file"
  end
end
