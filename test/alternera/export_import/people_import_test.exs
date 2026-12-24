defmodule Alternera.ExportImport.PeopleImportTest do
  @moduledoc """
  A tenant's people travel in an archive (format version 21, plan 072):
  matched by name, the stand-in by name, parts by system key; an update
  makes a person's parts the file's.
  """
  use Alternera.DataCase, async: true

  alias Alternera.ExportImport.{Archive, Importer, TenantResources}
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Systems
  alias Alternera.SettingsCache
  alias Alternera.TestHelpers

  setup do
    source = TestHelpers.create_tenant()
    target = TestHelpers.create_tenant()
    SettingsCache.update_tenant_settings_sync(source.id, source)
    SettingsCache.update_tenant_settings_sync(target.id, target)
    admin = admin(source)

    {:ok, erp} = Systems.create(source.id, admin, %{key: "erp", name: "ERP"})
    {:ok, crm} = Systems.create(source.id, admin, %{key: "crm", name: "CRM"})

    {:ok, mia} = People.create(source.id, admin, %{name: "Mia Ross", hours: "9-17"})

    {:ok, sam} =
      People.create(source.id, admin, %{
        name: "Sam Cole",
        title: "Head of finance",
        stands_in_id: mia.id,
        away_from: ~D[2026-12-20],
        away_until: ~D[2026-12-31],
        what_they_decide: "Payments."
      })

    {:ok, _} = People.set_part(sam, erp, admin, :decides)
    {:ok, _} = People.set_part(sam, crm, admin, :is_told)

    %{source: source, target: target, target_admin: admin(target)}
  end

  defp admin(tenant) do
    user = TestHelpers.create_user(%{})
    TestHelpers.create_membership(user, tenant, "tenant_admin")
    user
  end

  defp export!(tenant) do
    {:ok, resources} = TenantResources.export(tenant.id)
    {:ok, zip} = Archive.create_archive([], [], tenant, tenant_resources: resources)
    zip
  end

  test "the export carries people by name, parts by system key", ctx do
    {:ok, docs} = TenantResources.export(ctx.source.id)

    assert [
             %{"name" => "Mia Ross", "hours" => "9-17"} = mia,
             %{
               "name" => "Sam Cole",
               "kind" => "person",
               "title" => "Head of finance",
               "stands_in" => "Mia Ross",
               "away_from" => "2026-12-20",
               "what_they_decide" => "Payments.",
               "parts" => [
                 %{"system" => "crm", "part" => "is_told"},
                 %{"system" => "erp", "part" => "decides"}
               ]
             }
           ] = docs.people

    # Every field is stated, an empty list and a null included.
    assert %{"parts" => [], "stands_in" => nil, "away_until" => nil, "email" => nil} = mia
  end

  test "an import creates the people and their parts; a second is no change", ctx do
    zip = export!(ctx.source)

    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :create_only)
    assert preview.valid, inspect(preview.errors)
    assert preview.summary.people.create == 2

    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :create_only)
    assert results.people.created == 2, inspect(results.people)

    {:ok, sam} = People.get(ctx.target.id, ctx.target_admin, "Sam Cole")
    assert sam.stands_in.name == "Mia Ross"
    assert sam.away_until == ~D[2026-12-31]

    assert sam.roles |> Enum.map(&{&1.external_system.key, &1.part}) |> Enum.sort() ==
             [{"crm", :is_told}, {"erp", :decides}]

    {:ok, again} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    assert again.people.unchanged == 2, inspect(again.people)
  end

  test "an update makes a person's parts the file's", ctx do
    zip = export!(ctx.source)
    {:ok, _} = Importer.apply_import(zip, ctx.target.id, :create_only)

    {:ok, sam} = People.get(ctx.target.id, ctx.target_admin, "Sam Cole")
    {:ok, erp} = Systems.get(ctx.target.id, ctx.target_admin, "erp")
    {:ok, billing} = Systems.create(ctx.target.id, ctx.target_admin, %{key: "billing", name: "B"})
    {:ok, _} = People.set_part(sam, erp, ctx.target_admin, :looks_after)
    {:ok, _} = People.set_part(sam, billing, ctx.target_admin, :is_told)

    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    assert results.people.updated == 1, inspect(results.people)

    {:ok, sam} = People.get(ctx.target.id, ctx.target_admin, "Sam Cole")

    assert sam.roles |> Enum.map(&{&1.external_system.key, &1.part}) |> Enum.sort() ==
             [{"crm", :is_told}, {"erp", :decides}]
  end

  test "a part in a system that is not here is left out, with a warning", ctx do
    {:ok, _erp} = Systems.create(ctx.target.id, ctx.target_admin, %{key: "erp", name: "ERP"})
    zip = export!(ctx.source)

    {:ok, preview} =
      Importer.validate(zip, ctx.target.id, mode: :create_only, include_systems: false)

    assert preview.valid, inspect(preview.errors)

    assert Enum.any?(
             preview.warnings,
             &(&1 =~ "person Sam Cole: its part names the system \"crm\"")
           )

    {:ok, results} =
      Importer.apply_import(zip, ctx.target.id, :create_only, include_systems: false)

    assert results.people.created == 2, inspect(results.people)
    assert results.people.failed == 0
    assert [warning] = results.people.warnings
    assert warning =~ "\"crm\"" and warning =~ "the part is left out"

    {:ok, sam} = People.get(ctx.target.id, ctx.target_admin, "Sam Cole")
    assert Enum.map(sam.roles, &{&1.external_system.key, &1.part}) == [{"erp", :decides}]
  end

  test "a person back from leave, and one with no stand-in any more, are so here too", ctx do
    {:ok, _} = Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only)

    source_admin = admin(ctx.source)
    {:ok, sam} = People.get(ctx.source.id, source_admin, "Sam Cole")

    {:ok, _} =
      People.update(sam, source_admin, %{away_from: nil, away_until: nil, stands_in_id: nil})

    {:ok, docs} = TenantResources.export(ctx.source.id)

    assert %{"away_from" => nil, "away_until" => nil, "stands_in" => nil} =
             Enum.find(docs.people, &(&1["name"] == "Sam Cole"))

    {:ok, results} = Importer.apply_import(export!(ctx.source), ctx.target.id, :update_existing)
    assert results.people.updated == 1, inspect(results.people)

    {:ok, here} = People.get(ctx.target.id, ctx.target_admin, "Sam Cole")
    assert here.away_from == nil and here.away_until == nil
    assert here.stands_in_id == nil
  end

  test "a stated null clears a field, and is no change applied twice", ctx do
    {:ok, _} = Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only)

    docs = %{people: [%{"name" => "Sam Cole", "title" => nil, "away_until" => nil}]}
    {:ok, zip} = Archive.create_archive([], [], ctx.source, tenant_resources: docs)

    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    assert results.people.updated == 1, inspect(results.people)

    {:ok, sam} = People.get(ctx.target.id, ctx.target_admin, "Sam Cole")
    assert sam.title == nil and sam.away_until == nil
    # What the document leaves out stays.
    assert sam.away_from == ~D[2026-12-20]
    assert sam.stands_in.name == "Mia Ross"

    {:ok, again} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    assert again.people.unchanged == 1, inspect(again.people)
  end

  test "a stand-in who is not here leaves the person's stand-in as it is", ctx do
    {:ok, _} = Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only)

    docs = %{people: [%{"name" => "Sam Cole", "stands_in" => "Nobody Here"}]}
    {:ok, zip} = Archive.create_archive([], [], ctx.source, tenant_resources: docs)

    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    assert results.people.unchanged == 1, inspect(results.people)

    assert results.people.warnings == [
             "Sam Cole: its stands-in \"Nobody Here\" is not here: kept as it is"
           ]

    {:ok, sam} = People.get(ctx.target.id, ctx.target_admin, "Sam Cole")
    assert sam.stands_in.name == "Mia Ross"
  end

  test "the include toggle leaves people out", ctx do
    {:ok, results} =
      Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only,
        include_people: false
      )

    assert results.people.created == 0
    assert {:ok, []} = People.list(ctx.target.id, ctx.target_admin)
  end
end
