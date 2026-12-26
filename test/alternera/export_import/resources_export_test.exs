defmodule Alternera.ExportImport.ResourcesExportTest do
  @moduledoc """
  Resource-package records in an archive (spec 069, T054, format version
  18), on the finance package: `resources/<package>.<resource>.json` per
  resource, an import that matches records by primary key (then lookup
  key), referenced records first, a file of a package not in this build
  skipped with its refusal, and the lookup cache dropped afterwards.
  """

  # async: false — the import drops the lookup cache, whose tables are the node's.
  use Alternera.DataCase, async: false

  import Alternera.TestHelpers

  alias Alternera.ExportImport.{Archive, Importer, ResourceRecords}
  alias Alternera.Licensing
  alias Alternera.Resources.Cache
  alias Alternera.Resources.Records
  alias Alternera.Resources.Registry

  setup do
    source = create_tenant()
    target = create_tenant()
    admin = create_user(%{})
    create_membership(admin, source, "tenant_admin")
    ctx = %{tenant_id: source.id, actor: admin}

    {:ok, _} = Records.create(entry("currency"), ctx, %{code: "SEK", name: "Krona", decimals: 2})
    {:ok, _} = Records.create(entry("currency"), ctx, %{code: "JPY", name: "Yen", decimals: 0})
    {:ok, g} = Records.create(entry("unit_of_measure"), ctx, %{code: "G", name: "Gram"})

    {:ok, _} =
      Records.create(entry("unit_of_measure"), ctx, %{
        code: "KG",
        name: "Kilogram",
        factor: "1000",
        base_unit_id: g.id
      })

    {:ok, _} =
      Records.create(entry("vat_code"), ctx, %{
        code: "SE25",
        rate: "25.0",
        country_code: "SE",
        valid_from: ~D[2026-01-01]
      })

    %{source: source, target: target}
  end

  defp entry(id), do: Registry.get("finance.#{id}")

  defp export!(tenant) do
    {:ok, docs} = ResourceRecords.export(tenant.id)
    {:ok, zip} = Archive.create_archive([], [], tenant, resource_records: docs)
    zip
  end

  defp entries(zip) do
    {:ok, files} = :zip.unzip(zip, [:memory])
    Map.new(files, fn {name, content} -> {to_string(name), content} end)
  end

  defp records(tenant, id) do
    {:ok, %{records: records}} =
      Records.list(entry(id), %{tenant_id: tenant.id, actor: %{system: true}}, limit: 200)

    records
  end

  # An archive holding `docs` as `resources/` files, under `meta.yaml`'s
  # format `version`.
  defp archive(docs, version) do
    meta = "format_version: #{version}\nresource_type: archive\n"

    files =
      [{~c"meta.yaml", meta}] ++
        Enum.map(docs, fn doc ->
          {String.to_charlist("resources/#{doc["resource"]}.json"), Jason.encode!(doc)}
        end)

    {:ok, {_name, zip}} = :zip.create(~c"export.zip", files, [:memory])
    zip
  end

  test "the export writes a JSON file per resource with its records", %{source: source} do
    files = source |> export!() |> entries()

    for name <- ~w(finance.currency finance.unit_of_measure finance.vat_code) do
      assert Map.has_key?(files, "resources/#{name}.json"), "no file for #{name}"
    end

    currency = Jason.decode!(files["resources/finance.currency.json"])
    assert currency["format_version"] == 30
    assert currency["resource_type"] == "resource_records"
    assert currency["resource"] == "finance.currency"
    assert currency["records"] |> Enum.map(& &1["code"]) |> Enum.sort() == ~w(JPY SEK)
    assert Enum.all?(currency["records"], &is_binary(&1["id"]))
    refute Enum.any?(currency["records"], &Map.has_key?(&1, "tenant_id"))

    [vat] = Jason.decode!(files["resources/finance.vat_code.json"])["records"]
    assert vat["valid_from"] == "2026-01-01"
    assert is_binary(vat["rate"])

    meta = YamlElixir.read_from_string!(files["meta.yaml"])
    assert meta["format_version"] == 30
    assert meta["resource_counts"]["resource_records"] == 5
  end

  test "an import creates the records in another tenant, then finds them unchanged", %{
    source: source,
    target: target
  } do
    zip = export!(source)

    {:ok, preview} = Importer.validate(zip, target.id, mode: :update_existing)
    assert preview.valid, inspect(preview.errors)
    assert preview.summary.resources["finance.currency"] == %{create: 2, update: 0, skip: 0}

    {:ok, results} = Importer.apply_import(zip, target.id, :update_existing)

    assert %{created: 2, failed: 0} = results.resources["finance.currency"]
    assert %{created: 2, failed: 0} = results.resources["finance.unit_of_measure"]
    assert %{created: 1, failed: 0} = results.resources["finance.vat_code"]

    assert target |> records("currency") |> Enum.map(& &1.code) == ~w(JPY SEK)
    kg = target |> records("unit_of_measure") |> Enum.find(&(&1.code == "KG"))
    g = target |> records("unit_of_measure") |> Enum.find(&(&1.code == "G"))
    assert kg.base_unit_id == g.id
    # The source still holds every id, so the target's records have new ones.
    refute g.id in Enum.map(records(source, "unit_of_measure"), & &1.id)

    {:ok, again} = Importer.apply_import(zip, target.id, :update_existing)
    assert %{created: 0, updated: 0, unchanged: 2} = again.resources["finance.currency"]
    assert %{created: 0, updated: 0, unchanged: 2} = again.resources["finance.unit_of_measure"]
    assert %{unchanged: 1} = again.resources["finance.vat_code"]
  end

  test "an import updates a changed record, and Create only skips it", %{source: source} do
    {:ok, [currency | _]} = ResourceRecords.export(source.id)
    assert currency["resource"] == "finance.currency"

    records =
      Enum.map(currency["records"], fn
        %{"code" => "SEK"} = r -> %{r | "name" => "Svensk krona"}
        r -> r
      end)

    zip = archive([%{currency | "records" => records}], 18)

    {:ok, skipped} = Importer.apply_import(zip, source.id, :create_only)
    assert %{skipped: 2, updated: 0} = skipped.resources["finance.currency"]

    {:ok, results} = Importer.apply_import(zip, source.id, :update_existing)
    assert %{updated: 1, unchanged: 1, created: 0} = results.resources["finance.currency"]
    assert Enum.find(records(source, "currency"), &(&1.code == "SEK")).name == "Svensk krona"
  end

  test "a record whose parent comes later in the file imports after it", %{target: target} do
    g = Ecto.UUID.generate()
    kg = Ecto.UUID.generate()
    t = Ecto.UUID.generate()

    doc = %{
      "format_version" => 18,
      "resource_type" => "resource_records",
      "resource" => "finance.unit_of_measure",
      "records" => [
        %{"id" => t, "code" => "T", "name" => "Tonne", "factor" => "1000", "base_unit_id" => kg},
        %{
          "id" => kg,
          "code" => "KG",
          "name" => "Kilogram",
          "factor" => "1000",
          "base_unit_id" => g
        },
        %{"id" => g, "code" => "G", "name" => "Gram", "base_unit_id" => nil}
      ]
    }

    {:ok, results} = Importer.apply_import(archive([doc], 18), target.id, :update_existing)
    assert %{created: 3, failed: 0} = results.resources["finance.unit_of_measure"]

    units = target |> records("unit_of_measure") |> Map.new(&{&1.code, &1})
    # The ids were free, so they were kept.
    assert units["G"].id == g
    assert units["KG"].base_unit_id == g
    assert units["T"].base_unit_id == kg
  end

  test "a record whose reference resolves to nothing fails, the rest go on", %{target: target} do
    doc = %{
      "format_version" => 18,
      "resource_type" => "resource_records",
      "resource" => "finance.unit_of_measure",
      "records" => [
        %{"id" => Ecto.UUID.generate(), "code" => "G", "name" => "Gram"},
        %{
          "id" => Ecto.UUID.generate(),
          "code" => "KG",
          "name" => "Kilogram",
          "base_unit_id" => Ecto.UUID.generate()
        }
      ]
    }

    {:ok, results} = Importer.apply_import(archive([doc], 18), target.id, :update_existing)
    group = results.resources["finance.unit_of_measure"]
    assert %{created: 1, failed: 1} = group
    assert [error] = group.errors
    assert error =~ "KG"
    assert error =~ "base_unit_id"
  end

  test "Create only skips a record the tenant has, whatever its reference resolves to", %{
    target: target
  } do
    doc = fn base ->
      %{
        "format_version" => 18,
        "resource_type" => "resource_records",
        "resource" => "finance.unit_of_measure",
        "records" => [
          Map.merge(%{"id" => Ecto.UUID.generate(), "code" => "KG", "name" => "Kilogram"}, base)
        ]
      }
    end

    {:ok, results} = Importer.apply_import(archive([doc.(%{})], 18), target.id, :create_only)
    assert %{created: 1} = results.resources["finance.unit_of_measure"]

    # The tenant has KG: Create only leaves it, so a reference of the
    # file's that resolves to nothing is not a failure.
    dangling = doc.(%{"base_unit_id" => Ecto.UUID.generate()})
    {:ok, results} = Importer.apply_import(archive([dangling], 18), target.id, :create_only)
    group = results.resources["finance.unit_of_measure"]
    assert %{skipped: 1, failed: 0, errors: []} = group

    # Under the other modes the record would be written, so it still fails.
    {:ok, results} = Importer.apply_import(archive([dangling], 18), target.id, :update_existing)
    assert %{failed: 1} = results.resources["finance.unit_of_measure"]
  end

  test "a file of a package not in this build is skipped with the refusal", %{target: target} do
    doc = %{
      "format_version" => 18,
      "resource_type" => "resource_records",
      "resource" => "nope.thing",
      "records" => [%{"id" => Ecto.UUID.generate(), "code" => "X"}]
    }

    zip = archive([doc], 18)

    {:ok, preview} = Importer.validate(zip, target.id, mode: :update_existing)
    assert preview.valid, inspect(preview.errors)

    assert [%{resource_type: "resource_records", name: "nope.thing", action: :refused} = refused] =
             Enum.filter(preview.changes, &(&1.resource_type == "resource_records"))

    assert refused.errors == ["package `nope` is not in this build"]
    assert Enum.any?(preview.warnings, &(&1 =~ "package `nope` is not in this build"))

    {:ok, results} = Importer.apply_import(zip, target.id, :update_existing)

    assert %{skipped: 1, created: 0, errors: ["package `nope` is not in this build"]} =
             results.resources["nope.thing"]
  end

  test "a resource file that is not JSON is reported by name", %{target: target} do
    meta = "format_version: 18\nresource_type: archive\n"

    {:ok, {_name, zip}} =
      :zip.create(
        ~c"export.zip",
        [{~c"meta.yaml", meta}, {~c"resources/finance.currency.json", "{\"records\": ["}],
        [:memory]
      )

    {:ok, preview} = Importer.validate(zip, target.id, mode: :update_existing)
    refute preview.valid

    assert Enum.any?(
             preview.errors,
             &(&1 =~ "resources/finance.currency.json is not valid JSON")
           ),
           inspect(preview.errors)
  end

  test "a format 17 archive still imports", %{target: target} do
    doc = %{
      "format_version" => 17,
      "resource_type" => "resource_records",
      "resource" => "finance.currency",
      "records" => [%{"id" => Ecto.UUID.generate(), "code" => "NOK", "name" => "Krone"}]
    }

    {:ok, results} = Importer.apply_import(archive([doc], 17), target.id, :update_existing)
    assert %{created: 1} = results.resources["finance.currency"]
    assert [%{code: "NOK"}] = records(target, "currency")
  end

  test "an import drops the resource's cached lookups", %{source: source} do
    assert {:ok, %{"name" => "Krona"}} = Cache.lookup(source.id, "finance.currency", "SEK")

    {:ok, [currency | _]} = ResourceRecords.export(source.id)

    records =
      Enum.map(currency["records"], fn
        %{"code" => "SEK"} = r -> %{r | "name" => "Svensk krona"}
        r -> r
      end)

    {:ok, _} =
      Importer.apply_import(
        archive([%{currency | "records" => records}], 18),
        source.id,
        :update_existing
      )

    assert {:ok, %{"name" => "Svensk krona"}} = Cache.lookup(source.id, "finance.currency", "SEK")
  end

  test "without the resources licence the export leaves them out and the import skips them",
       %{source: source, target: target} do
    zip = export!(source)

    Licensing.put_test_override(:features, %{resources: false})

    assert {:ok, []} = ResourceRecords.export(source.id)

    {:ok, results} = Importer.apply_import(zip, target.id, :update_existing)
    assert %{skipped: 2, created: 0, errors: [reason]} = results.resources["finance.currency"]
    assert reason =~ "not licensed"
    assert records(target, "currency") == []
  end
end
