defmodule Alternera.ExportImport.ImportMalformedYamlTest do
  @moduledoc """
  YAML carries whatever the author wrote. An archive entry that parses to a
  scalar or a list is not a document, and the importer indexed it with string
  keys — so `settings.yaml` holding `- a`, a `meta.yaml` holding `hello`, a
  test file holding a bare string or `type: 1` raised out of the preview: a
  500 on the API and a dead LiveView on the import page, for a file the user
  could simply have been told about.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.ExportImport.Importer

  setup do
    %{tenant: create_tenant()}
  end

  defp zip(entries) do
    {:ok, {_name, binary}} =
      :zip.create(~c"export.zip", Enum.map(entries, fn {n, c} -> {to_charlist(n), c} end), [
        :memory
      ])

    binary
  end

  test "a settings.yaml that is a list is an error, not a crash", %{tenant: tenant} do
    archive = zip([{"meta.yaml", "format_version: 1\n"}, {"settings.yaml", "- a\n- b\n"}])

    assert {:ok, preview} = Importer.validate(archive, tenant.id)
    refute preview.valid
    assert Enum.any?(preview.errors, &(&1 =~ "tenant settings"))

    assert {:error, errors} = Importer.apply_import(archive, tenant.id, :create_only)
    assert Enum.any?(errors, &(&1 =~ "tenant settings"))
  end

  test "a meta.yaml that is a scalar falls back to format version 1", %{tenant: tenant} do
    archive =
      zip([
        {"meta.yaml", "hello\n"},
        {"tests/a.yaml", "name: From archive\ntype: mock\n"}
      ])

    assert {:ok, preview} = Importer.validate(archive, tenant.id)
    assert preview.format_version == 1
    assert preview.valid
  end

  test "a test document that is a scalar is an error, not a crash", %{tenant: tenant} do
    archive = zip([{"meta.yaml", "format_version: 1\n"}, {"tests/a.yaml", "just a string\n"}])

    assert {:ok, preview} = Importer.validate(archive, tenant.id)
    refute preview.valid
    assert "tests/a.yaml: it is not a document" in preview.errors
  end

  test "an entry of any group that is not a document is named by its file", %{tenant: tenant} do
    archive =
      zip([
        {"meta.yaml", "format_version: 28\n"},
        {"pipelines/a.yaml", "- a list\n"},
        {"clients/b.yaml", "42\n"},
        {"requests/c.yaml", "a string\n"},
        {"resources/d.json", "[1, 2]"}
      ])

    assert {:ok, preview} = Importer.validate(archive, tenant.id)
    refute preview.valid

    for file <- ~w(pipelines/a.yaml clients/b.yaml requests/c.yaml resources/d.json) do
      assert "#{file}: it is not a document" in preview.errors, inspect(preview.errors)
    end

    assert {:error, errors} = Importer.apply_import(archive, tenant.id, :update_existing)
    assert "clients/b.yaml: it is not a document" in errors
  end

  test "a non-string test type is an error, not a crash", %{tenant: tenant} do
    yaml = "format_version: 1\nresource_type: test\nname: Numbered\ntype: 1\n"

    assert {:ok, preview} = Importer.validate(yaml, tenant.id)
    refute preview.valid
    assert Enum.any?(preview.errors, &(&1 =~ "type must be a string"))

    assert {:error, errors} = Importer.apply_import(yaml, tenant.id, :create_only)
    assert Enum.any?(errors, &(&1 =~ "type must be a string"))
  end

  test "a settings section that is not an object is named in the results", %{tenant: tenant} do
    yaml = "format_version: 1\nresource_type: tenant_settings\nssl: foo\npool: 3\n"

    assert {:ok, results} = Importer.apply_import(yaml, tenant.id, :update_existing)
    assert results.settings.failed == 1
    assert Enum.any?(results.settings.errors, &(&1 =~ "pool"))
  end

  test "a storage section that is not an object is named too", %{tenant: tenant} do
    # The storage section is split between two actions before the groups run,
    # and the split dropped a non-object without a word: `updated: 0,
    # failed: 0, errors: []`.
    yaml = "format_version: 1\nresource_type: tenant_settings\nstorage: 500\n"

    assert {:ok, results} = Importer.apply_import(yaml, tenant.id, :update_existing)
    assert results.settings.failed == 1
    assert [error] = results.settings.errors
    assert error =~ "storage settings: expected an object, got 500"
  end
end
