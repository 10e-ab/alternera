defmodule Alternera.ExportImport.SystemsImportTest do
  @moduledoc """
  A tenant's systems, their endpoints and its dismissed hosts travel in an
  archive (format version 19, spec 070 FR-018): matched by system key and
  by host, an endpoint's environment by name.
  """
  use Alternera.DataCase, async: true

  require Ash.Query

  alias Alternera.ExportImport.{Archive, Importer, TenantResources}
  alias Alternera.Landscape.Systems
  alias Alternera.SettingsCache
  alias Alternera.TestHelpers
  alias Alternera.Testing.Environment

  setup do
    source = TestHelpers.create_tenant()
    target = TestHelpers.create_tenant()
    SettingsCache.update_tenant_settings_sync(source.id, source)
    SettingsCache.update_tenant_settings_sync(target.id, target)

    staging =
      Environment
      |> Ash.Changeset.for_create(:create, %{name: "staging"}, tenant: source.id)
      |> Ash.create!(authorize?: false)

    admin = admin(source)

    {:ok, _erp} =
      Systems.create(
        source.id,
        admin,
        %{
          key: "erp",
          name: "ERP",
          kind: :erp,
          criticality: :high,
          description: "Orders",
          what_it_is: "The ledger.",
          run_by: "Finance IT",
          requires_yes: true
        },
        [
          %{host_pattern: "api.erp.example"},
          %{host_pattern: "*.erp-test.example", environment_id: staging.id}
        ]
      )

    {:ok, _crm} = Systems.create(source.id, admin, %{key: "crm", name: "CRM"})
    {:ok, 1} = Systems.dismiss(source.id, admin, ["telemetry.example"])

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

  test "the export carries systems by key, endpoints with environments by name", ctx do
    {:ok, docs} = TenantResources.export(ctx.source.id)

    assert [
             %{"key" => "crm", "name" => "CRM", "kind" => "other"} = crm,
             %{
               "key" => "erp",
               "kind" => "erp",
               "criticality" => "high",
               "lifecycle" => "active",
               "description" => "Orders",
               "what_it_is" => "The ledger.",
               "run_by" => "Finance IT",
               "requires_yes" => true,
               "endpoints" => [
                 %{"host_pattern" => "*.erp-test.example", "environment" => "staging"},
                 %{"host_pattern" => "api.erp.example"} = every
               ]
             }
           ] = docs.systems

    # Every field is stated, an empty list and a null included: an update
    # then clears them in the target too.
    assert %{"endpoints" => [], "callers" => [], "description" => nil} = crm
    refute Map.has_key?(every, "environment")
    assert docs.dismissed_hosts == [%{"host" => "telemetry.example"}]
  end

  test "an import creates the systems, endpoints and dismissed hosts in another tenant", ctx do
    zip = export!(ctx.source)

    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :create_only)
    assert preview.valid, inspect(preview.errors)
    assert preview.summary.systems.create == 2
    assert preview.summary.dismissed_hosts.create == 1

    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :create_only)
    assert results.systems.created == 2, inspect(results.systems)
    assert results.dismissed_hosts.created == 1, inspect(results.dismissed_hosts)

    {:ok, erp} = Systems.get(ctx.target.id, ctx.target_admin, "erp")
    assert erp.kind == :erp
    assert erp.criticality == :high
    assert erp.what_it_is == "The ledger."
    assert erp.run_by == "Finance IT"
    assert erp.requires_yes

    [staging] =
      Environment
      |> Ash.Query.filter(name == "staging")
      |> Ash.read!(tenant: ctx.target.id, authorize?: false)

    assert erp.endpoints |> Enum.map(&{&1.host_pattern, &1.environment_id}) |> Enum.sort() ==
             [{"*.erp-test.example", staging.id}, {"api.erp.example", nil}]

    assert {:ok, [%{host: "telemetry.example"}]} =
             Systems.dismissed_hosts(ctx.target.id, ctx.target_admin)

    {:ok, again} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    assert again.systems.unchanged == 2, inspect(again.systems)
    assert again.dismissed_hosts.unchanged == 1
  end

  test "an update makes a system's endpoints the file's, matched by key", ctx do
    {:ok, _} = Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only)
    {:ok, erp} = Systems.get(ctx.target.id, ctx.target_admin, "erp")
    {:ok, _} = Systems.add_endpoint(erp, ctx.target_admin, %{host_pattern: "old.erp.example"})
    {:ok, _} = Systems.update(erp, ctx.target_admin, %{name: "Renamed"})

    {:ok, results} = Importer.apply_import(export!(ctx.source), ctx.target.id, :update_existing)
    assert results.systems.updated == 1, inspect(results.systems)

    {:ok, erp} = Systems.get(ctx.target.id, ctx.target_admin, "erp")
    assert erp.name == "ERP"
    refute Enum.any?(erp.endpoints, &(&1.host_pattern == "old.erp.example"))
    assert length(erp.endpoints) == 2
  end

  test "an endpoint another system here holds refuses the system, naming it", ctx do
    {:ok, _} =
      Systems.create(ctx.target.id, ctx.target_admin, %{key: "legacy", name: "Legacy"}, [
        %{host_pattern: "api.erp.example"}
      ])

    {:ok, results} = Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only)
    assert results.systems.created == 1
    assert results.systems.failed == 1
    assert Enum.any?(results.systems.errors, &(&1 =~ "Legacy (legacy)"))
  end

  test "a system's clients and sites travel by name and are found here", ctx do
    client = TestHelpers.create_client(ctx.source, %{display_name: "Shop backend"})
    {:ok, crm} = Systems.get(ctx.source.id, admin(ctx.source), "crm")
    {:ok, _crm} = Systems.set_callers(crm, admin(ctx.source), ["client:#{client.id}"])

    {:ok, docs} = TenantResources.export(ctx.source.id)

    assert %{"callers" => [%{"client" => "Shop backend"}]} =
             Enum.find(docs.systems, &(&1["key"] == "crm"))

    {:ok, results} = Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only)
    assert results.systems.created == 2, inspect(results.systems)

    [here] =
      Alternera.Accounts.Client
      |> Ash.Query.filter(display_name == "Shop backend")
      |> Ash.read!(tenant: ctx.target.id, authorize?: false)

    {:ok, crm} = Systems.get(ctx.target.id, ctx.target_admin, "crm")
    assert crm.callers == ["client:#{here.id}"]
  end

  test "a system's last endpoint and caller removed are removed by an update", ctx do
    client = TestHelpers.create_client(ctx.source, %{display_name: "Shop backend"})
    source_admin = admin(ctx.source)
    {:ok, erp} = Systems.get(ctx.source.id, source_admin, "erp")
    {:ok, _erp} = Systems.set_callers(erp, source_admin, ["client:#{client.id}"])

    {:ok, _} = Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only)
    {:ok, here} = Systems.get(ctx.target.id, ctx.target_admin, "erp")
    assert length(here.endpoints) == 2 and length(here.callers) == 1

    {:ok, erp} = Systems.get(ctx.source.id, source_admin, "erp")
    for endpoint <- erp.endpoints, do: :ok = Systems.delete_endpoint(endpoint, source_admin)
    {:ok, _erp} = Systems.set_callers(erp, source_admin, [])
    {:ok, _erp} = Systems.update(erp, source_admin, %{run_by: nil})

    {:ok, results} = Importer.apply_import(export!(ctx.source), ctx.target.id, :update_existing)
    assert results.systems.updated == 1, inspect(results.systems)

    {:ok, here} = Systems.get(ctx.target.id, ctx.target_admin, "erp")
    assert here.endpoints == []
    assert here.callers == []
    assert here.run_by == nil
  end

  test "a client the target has not got is left out of the system's", ctx do
    client = TestHelpers.create_client(ctx.source, %{display_name: "Shop backend"})
    {:ok, crm} = Systems.get(ctx.source.id, admin(ctx.source), "crm")
    {:ok, _crm} = Systems.set_callers(crm, admin(ctx.source), ["client:#{client.id}"])

    {:ok, results} =
      Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only,
        include_clients: false
      )

    assert results.systems.created == 2, inspect(results.systems)
    {:ok, crm} = Systems.get(ctx.target.id, ctx.target_admin, "crm")
    assert crm.callers == []
  end

  test "the include toggles leave the groups out", ctx do
    {:ok, results} =
      Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only,
        include_systems: false,
        include_dismissed_hosts: false
      )

    assert results.systems.created == 0
    assert results.dismissed_hosts.created == 0
    assert {:ok, []} = Systems.list(ctx.target.id, ctx.target_admin)
  end
end
