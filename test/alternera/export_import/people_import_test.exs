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

    refute Map.has_key?(mia, "parts")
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

  test "a part in a system that is not here refuses the person", ctx do
    {:ok, results} =
      Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only,
        include_systems: false
      )

    assert results.people.created == 1
    assert results.people.failed == 1
    assert Enum.any?(results.people.errors, &(&1 =~ "\"crm\""))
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
