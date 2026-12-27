defmodule Alternera.ExportImport.RequestSpecImportTest do
  @moduledoc """
  A request that changes a spec travels with the spec's name and the
  landscape it last met the spec at (`ExportImport.RequestSpecs`): in the
  target it names the spec there, its rows are matched to the spec's rows
  there, and what it changes is what it changed in the source.
  """
  use Alternera.DataCase, async: true

  import Alternera.SpecsFixtures

  alias Alternera.ExportImport.{Archive, Importer, IntakeRecords, SpecRecords, TenantResources}
  alias Alternera.Intakes.ScenarioChanges
  alias Alternera.Intakes.SpecChange
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Landscape.Systems
  alias Alternera.SettingsCache
  alias Alternera.Specs.Library
  alias Alternera.TestHelpers

  setup do
    source = TestHelpers.create_tenant()
    target = TestHelpers.create_tenant()
    SettingsCache.update_tenant_settings_sync(source.id, source)
    SettingsCache.update_tenant_settings_sync(target.id, target)
    admin = member(source, "tenant_admin")
    target_admin = member(target, "tenant_admin")

    {:ok, crm} = Systems.create(source.id, admin, %{key: "crm", name: "CRM"})
    {:ok, erp} = Systems.create(source.id, admin, %{key: "erp", name: "ERP"})
    {:ok, spec} = Library.create(source.id, admin, %{name: "Sales quotations"})
    {:ok, _} = Library.link(source.id, admin, spec.id, :system, crm.id, role: "sends")
    {:ok, _} = Library.link(source.id, admin, spec.id, :system, erp.id, role: "receives")

    {:ok, create} =
      Library.put_flow(source.id, admin, spec.id, %{name: "Create", from: [crm.id], to: [erp.id]})

    {:ok, cancel} = Library.put_flow(source.id, admin, spec.id, %{name: "Cancel", from: [crm.id]})
    {:ok, _} = Library.put_data_row(source.id, admin, spec.id, %{what: "Quotation"})

    {:ok, type} =
      Types.create(source.id, admin, %{key: "request", name: "Request"}, [
        %{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}
      ])

    {:ok, request} =
      Submissions.start(source.id, admin, type.id, "Quotations, reworked", %{}, spec_id: spec.id)

    # Create is renamed (the same row), Cancel goes, Approve comes.
    {:ok, request} =
      Submissions.save(request, admin, %{
        flows: [Map.put(create, "name", "Create an order"), %{"name" => "Approve"}],
        data_rows: request.data_rows ++ [%{"what" => "Customer"}]
      })

    %{
      source: source,
      target: target,
      admin: admin,
      target_admin: target_admin,
      spec: spec,
      request: request,
      create: create,
      cancel: cancel
    }
  end

  defp export!(tenant, opts \\ []) do
    {:ok, requests} = IntakeRecords.export(tenant.id, requests: true)
    {:ok, specs} = SpecRecords.export(tenant.id)
    {:ok, resources} = TenantResources.export(tenant.id)
    records = if opts[:specs] == false, do: requests, else: Map.merge(requests, specs)

    {:ok, zip} =
      Archive.create_archive([], [], tenant,
        include_settings: false,
        tenant_resources: Map.take(resources, [:systems]),
        intake_records: records
      )

    zip
  end

  defp request!(tenant, actor) do
    {:ok, [request]} = Submissions.list(tenant.id, actor)
    {:ok, request} = Submissions.get(tenant.id, actor, request.id)
    request
  end

  defp spec!(tenant, actor) do
    {:ok, [%{spec: spec}]} = Library.list(tenant.id, actor)
    {:ok, view} = Library.get(tenant.id, actor, spec.id)
    view
  end

  defp changes!(request) do
    {:ok, changes} = SpecChange.landscape_changes(request)

    Map.new(changes, fn
      {:kept, kept} -> {:kept, kept}
      {part, rows} -> {part, Enum.map(rows, &{&1.name, &1.change})}
    end)
  end

  test "the document names the spec and carries the base, systems by key", ctx do
    {:ok, %{requests: [doc]}} = IntakeRecords.export(ctx.source.id, requests: true)

    assert doc["spec"] == "Sales quotations"

    assert %{"systems" => systems, "flows" => [create, cancel], "data_rows" => [_]} =
             doc["spec_base"]

    assert systems == [
             %{"system" => "crm", "role" => "sends"},
             %{"system" => "erp", "role" => "receives"}
           ]

    assert %{"name" => "Create", "from" => ["crm"], "to" => ["erp"]} = create
    assert create["id"] == ctx.create["id"]
    assert cancel["name"] == "Cancel"
    refute Map.has_key?(doc["spec_base"], "request")
  end

  test "a scenario change names the spec's scenario by its sentence, and the one there", ctx do
    source = ctx.source.id
    {:ok, _} = Library.add_feature(source, ctx.admin, ctx.spec.id, "Create")

    {:ok, sent} =
      Library.add_scenario(source, ctx.admin, ctx.spec.id, %{
        feature: "Create",
        text: "A quotation is sent to the ERP"
      })

    {:ok, gone} =
      Library.add_scenario(source, ctx.admin, ctx.spec.id, %{
        feature: "Create",
        text: "A quotation is printed"
      })

    request = request!(ctx.source, ctx.admin)

    {:ok, request} =
      ScenarioChanges.reword(request, ctx.admin, sent.id, %{text: "Sent within a minute"})

    {:ok, request} = ScenarioChanges.remove(request, ctx.admin, gone.id)
    {:ok, _} = ScenarioChanges.add(request, ctx.admin, %{feature: "Create", text: "By mail"})

    {:ok, %{requests: [doc]}} = IntakeRecords.export(source, requests: true)

    assert [
             %{"kind" => "reworded", "scenario" => "A quotation is sent to the ERP"} = reworded,
             %{"kind" => "removed", "scenario" => "A quotation is printed"},
             %{"kind" => "added"} = added
           ] = doc["scenario_changes"]

    refute Map.has_key?(reworded, "scenario_id")
    refute Map.has_key?(added, "scenario")

    {:ok, results} =
      Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only,
        actor: ctx.target_admin
      )

    assert results.requests.errors == []

    spec = spec!(ctx.target, ctx.target_admin)
    there = for feature <- spec.features, item <- feature.scenarios, do: item.scenario
    by_text = Map.new(there, &{&1.text, &1.id})
    request = request!(ctx.target, ctx.target_admin)

    assert [
             %{
               "kind" => "reworded",
               "scenario_id" => reworded_id,
               "text" => "Sent within a minute"
             },
             %{"kind" => "removed", "scenario_id" => removed_id},
             %{"kind" => "added", "text" => "By mail"} = added
           ] = request.scenario_changes

    assert reworded_id == by_text["A quotation is sent to the ERP"]
    assert removed_id == by_text["A quotation is printed"]
    refute reworded_id == sent.id
    refute Map.has_key?(added, "scenario_id")

    # Built there, the changes land in the spec there.
    {:ok, request} = Submissions.submit(request, ctx.target_admin, %{})
    {:ok, request} = Submissions.transition(request, ctx.target_admin, :approved)
    request = proven!(request, ctx.target_admin)
    {:ok, _built} = Submissions.transition(request, ctx.target_admin, :built)

    spec = spec!(ctx.target, ctx.target_admin)

    assert for(feature <- spec.features, item <- feature.scenarios, do: item.scenario.text) ==
             ["Sent within a minute", "By mail"]
  end

  test "a request lands on the spec there and changes what it changed here", ctx do
    before = changes!(ctx.request)

    assert before.flows == [
             {"Approve", :added},
             {"Create an order", :changed},
             {"Cancel", :removed}
           ]

    {:ok, results} =
      Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only,
        actor: ctx.target_admin
      )

    assert results.requests.created == 1
    assert results.requests.errors == []
    assert results.specs.created == 1

    spec = spec!(ctx.target, ctx.target_admin)
    request = request!(ctx.target, ctx.target_admin)
    assert request.spec_id == spec.spec.id
    assert request.spec.name == "Sales quotations"

    # The spec's rows have their own ids there, and the request's follow.
    [create, cancel] = spec.flows
    refute create["id"] == ctx.create["id"]
    assert Enum.find(request.flows, &(&1["name"] == "Create an order"))["id"] == create["id"]
    assert Enum.map(request.spec_base["flows"], & &1["id"]) == [create["id"], cancel["id"]]

    assert changes!(request) == before

    # Built there, the spec there gets the request's changes.
    {:ok, request} = Submissions.submit(request, ctx.target_admin, %{})
    {:ok, request} = Submissions.transition(request, ctx.target_admin, :approved)
    {:ok, _built} = Submissions.transition(request, ctx.target_admin, :built)

    spec = spec!(ctx.target, ctx.target_admin)
    assert Enum.map(spec.flows, & &1["name"]) == ["Create an order", "Approve"]
    assert hd(spec.flows)["id"] == create["id"]
    assert Enum.map(spec.data_rows, & &1["what"]) == ["Quotation", "Customer"]
  end

  test "a second import of the same file changes nothing", ctx do
    zip = export!(ctx.source)

    {:ok, _} =
      Importer.apply_import(zip, ctx.target.id, :create_only, actor: ctx.target_admin)

    first = request!(ctx.target, ctx.target_admin)

    {:ok, again} =
      Importer.apply_import(zip, ctx.target.id, :update_existing, actor: ctx.target_admin)

    assert again.requests.updated == 0
    assert again.requests.unchanged == 1

    second = request!(ctx.target, ctx.target_admin)
    assert second.flows == first.flows
    assert second.spec_base == first.spec_base
  end

  test "a built request carries both sides of its base", ctx do
    {:ok, request} = Submissions.submit(ctx.request, ctx.admin, %{})
    {:ok, request} = Submissions.transition(request, ctx.admin, :approved)
    {:ok, _built} = Submissions.transition(request, ctx.admin, :built)

    {:ok, _} =
      Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only,
        actor: ctx.target_admin
      )

    request = request!(ctx.target, ctx.target_admin)
    spec = spec!(ctx.target, ctx.target_admin)
    assert request.status == :built
    assert request.spec_id == spec.spec.id
    assert Enum.map(request.spec_base["flows"], & &1["id"]) == Enum.map(spec.flows, & &1["id"])

    assert Enum.map(request.spec_base["request"]["flows"], & &1["id"]) ==
             Enum.map(request.flows, & &1["id"])

    assert changes!(request) == %{systems: [], flows: [], data_rows: [], kept: []}
  end

  test "without its spec in the tenant the request is imported with none, and that is said",
       ctx do
    {:ok, results} =
      Importer.apply_import(export!(ctx.source, specs: false), ctx.target.id, :create_only,
        actor: ctx.target_admin
      )

    assert results.requests.created == 1
    assert [line] = results.requests.errors

    assert line =~
             "Quotations, reworked: the spec Sales quotations it changes is not in the tenant"

    request = request!(ctx.target, ctx.target_admin)
    assert request.spec_id == nil
    assert Enum.map(request.flows, & &1["name"]) == ["Create an order", "Approve"]
  end
end
