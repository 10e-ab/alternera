defmodule Alternera.ExportImport.SpecsImportTest do
  @moduledoc """
  A tenant's specs travel in an archive (format version 29,
  `ExportImport.SpecRecords`): matched by name whatever its case, a
  scenario by its text; what a spec links to and the tests that prove its
  scenarios travel by name, and one the target lacks is left out with a
  warning. The preview counts what the apply writes in each mode, and a
  second import of the same file changes nothing.
  """
  use Alternera.DataCase, async: true

  import Alternera.SpecsFixtures

  require Ash.Query

  alias Alternera.ExportImport.{Archive, Importer, SpecRecords, TenantResources}
  alias Alternera.Landscape.Systems
  alias Alternera.Mcp.VersionTools
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.Pipeline
  alias Alternera.SettingsCache
  alias Alternera.Specs.Library
  alias Alternera.Specs.Spec
  alias Alternera.TestHelpers

  @accepts "An accepted quotation becomes a sales order"
  @expired "An expired quotation is refused"
  @changed "A changed quotation updates its order"

  setup do
    source = TestHelpers.create_tenant()
    target = TestHelpers.create_tenant()
    SettingsCache.update_tenant_settings_sync(source.id, source)
    SettingsCache.update_tenant_settings_sync(target.id, target)
    admin = member(source, "tenant_admin")

    {:ok, crm} = Systems.create(source.id, admin, %{key: "crm", name: "CRM"})
    pipeline = pipeline!(source, "quotations-to-erp")
    accepts = pipeline_test!(pipeline, "accepts a quotation")
    refuses = pipeline_test!(pipeline, "refuses an expired one")

    {:ok, api} =
      ApiDefinition.create(
        %{
          tenant_id: source.id,
          name: "Quotations API",
          namespace: "quotations",
          document: %{
            "openapi" => "3.1.0",
            "info" => %{"title" => "Quotations", "version" => "1"},
            "paths" => %{}
          }
        },
        actor: admin,
        tenant: source.id
      )

    {:ok, spec} =
      Library.create(source.id, admin, %{
        name: "Sales quotations",
        summary: "An accepted quotation becomes a sales order.",
        features: ["Accepting", "Changing", "Empty"]
      })

    add = fn feature, text, attrs ->
      {:ok, scenario} =
        Library.add_scenario(
          source.id,
          admin,
          spec.id,
          Map.merge(%{feature: feature, text: text}, attrs)
        )

      scenario
    end

    first =
      add.("Accepting", @accepts, %{
        given: ["a quotation in the CRM"],
        when: "it is accepted",
        then: ["the ERP has a sales order", "the CRM has its number"],
        added_in_version: 1
      })

    second = add.("Accepting", @expired, %{question: "What does the CRM show?"})
    _third = add.("Changing", @changed, %{})

    {:ok, _} = Library.link(source.id, admin, spec.id, :system, crm.id, role: "sends")
    {:ok, _} = Library.link(source.id, admin, spec.id, :pipeline, pipeline.id)
    {:ok, _} = Library.link(source.id, admin, spec.id, :api_definition, api.id)
    {:ok, _} = Library.link_test(source.id, admin, first.id, accepts.id)
    {:ok, _} = Library.link_test(source.id, admin, second.id, refuses.id)

    %{
      source: source,
      target: target,
      admin: admin,
      target_admin: member(target, "tenant_admin"),
      spec: spec,
      pipeline: pipeline
    }
  end

  # The source's specs alone, or with what they point at (`:all`).
  defp export!(tenant, with \\ :all) do
    {:ok, specs} = SpecRecords.export(tenant.id)

    if with == :all do
      {:ok, resources} = TenantResources.export(tenant.id)
      pipelines = Ash.read!(Pipeline, tenant: tenant.id, authorize?: false)

      {:ok, definitions} =
        ApiDefinition.list_for_tenant(tenant.id, tenant: tenant.id, authorize?: false)

      {:ok, zip} =
        Archive.create_archive([], pipelines, tenant,
          include_settings: false,
          tenant_resources: Map.take(resources, [:systems]),
          api_definitions: definitions,
          intake_records: specs
        )

      zip
    else
      {:ok, zip} =
        Archive.create_archive([], [], tenant, include_settings: false, intake_records: specs)

      zip
    end
  end

  defp view!(tenant, actor, name \\ "Sales quotations") do
    {:ok, specs} = Library.list(tenant.id, actor)
    %{spec: spec} = Enum.find(specs, &(String.downcase(&1.spec.name) == String.downcase(name)))
    {:ok, %{} = view} = Library.get(tenant.id, actor, spec.id)
    view
  end

  defp scenarios(view) do
    for feature <- view.features, row <- feature.scenarios do
      {feature.name, row.scenario.position, row.scenario.text,
       Enum.map(row.tests, &{&1.pipeline, &1.name})}
    end
  end

  defp scenario(view, text) do
    view.features
    |> Enum.flat_map(& &1.scenarios)
    |> Enum.find(&(&1.scenario.text == text))
  end

  # The preview's counts and the apply's must tell the same story.
  defp import!(zip, tenant, mode, opts \\ []) do
    {:ok, preview} = Importer.validate(zip, tenant.id, Keyword.put(opts, :mode, mode))
    assert preview.valid, inspect(preview.errors)
    {:ok, results} = Importer.apply_import(zip, tenant.id, mode, opts)
    assert results.specs.failed == 0, inspect(results.specs)

    counts = Map.get(preview.summary, :specs, %{create: 0, update: 0, skip: 0})
    assert counts.create == results.specs.created, inspect({counts, results.specs})
    assert counts.update == results.specs.updated, inspect({counts, results.specs})

    assert counts.skip == results.specs.unchanged + results.specs.skipped,
           inspect({counts, results.specs})

    for warning <- results.specs.warnings do
      assert warning in preview.warnings
    end

    {preview, results}
  end

  test "the export carries a spec with its scenarios, links and tests by name", ctx do
    {:ok, %{specs: [doc]}} = SpecRecords.export(ctx.source.id)

    assert %{
             "name" => "Sales quotations",
             "summary" => "An accepted quotation becomes a sales order.",
             "version" => 0,
             "features" => ["Accepting", "Changing", "Empty"],
             "scenarios" => [first, second, third],
             "links" => links
           } = doc

    refute Map.has_key?(doc, "id")

    assert first == %{
             "feature" => "Accepting",
             "position" => 0,
             "text" => @accepts,
             "given" => ["a quotation in the CRM"],
             "when" => "it is accepted",
             "then" => ["the ERP has a sales order", "the CRM has its number"],
             "added_in_version" => 1,
             "tests" => [%{"pipeline" => "quotations-to-erp", "test" => "accepts a quotation"}]
           }

    assert %{"position" => 1, "question" => "What does the CRM show?"} = second
    assert third == %{"feature" => "Changing", "position" => 0, "text" => @changed}

    assert Enum.sort_by(links, & &1["kind"]) == [
             %{"kind" => "api_definition", "name" => "Quotations API"},
             %{"kind" => "pipeline", "name" => "quotations-to-erp"},
             %{"kind" => "system", "key" => "crm", "name" => "CRM", "role" => "sends"}
           ]

    {:ok, contents} = Archive.extract_archive(export!(ctx.source, :specs))
    assert contents.meta["format_version"] == 30
    assert contents.meta["resource_counts"]["specs"] == 1
    assert [%{"name" => "Sales quotations"}] = contents.specs

    # `only:` keeps the ticked specs.
    assert {:ok, %{specs: []}} = SpecRecords.export(ctx.source.id, only: [Ash.UUID.generate()])
    assert {:ok, %{specs: [_]}} = SpecRecords.export(ctx.source.id, only: [ctx.spec.id])
  end

  test "a spec round trips with its links and tests, and a second import changes nothing", ctx do
    zip = export!(ctx.source)

    {preview, results} = import!(zip, ctx.target, :create_only, actor: ctx.target_admin)
    assert preview.summary.specs == %{create: 1, update: 0, skip: 0}
    assert results.specs.created == 1
    assert results.specs.warnings == []

    assert Enum.any?(
             preview.changes,
             &match?(%{resource_type: "spec", action: :create, name: "Sales" <> _}, &1)
           )

    assert :specs in preview.work_groups

    view = view!(ctx.target, ctx.target_admin)
    assert view.spec.summary == "An accepted quotation becomes a sales order."
    assert view.spec.features == ["Accepting", "Changing", "Empty"]

    assert scenarios(view) == [
             {"Accepting", 0, @accepts, [{"quotations-to-erp", "accepts a quotation"}]},
             {"Accepting", 1, @expired, [{"quotations-to-erp", "refuses an expired one"}]},
             {"Changing", 0, @changed, []}
           ]

    first = scenario(view, @accepts).scenario
    assert first.given == ["a quotation in the CRM"]
    assert first.when == "it is accepted"
    assert first.then == ["the ERP has a sales order", "the CRM has its number"]
    assert first.added_in_version == 1
    assert scenario(view, @expired).scenario.question == "What does the CRM show?"

    assert [%{name: "CRM", role: "sends", exists?: true}] = view.participants
    assert [%{name: "quotations-to-erp", exists?: true}] = view.pipelines
    assert [%{name: "Quotations API", exists?: true}] = view.api_definitions

    # The same file again, in every mode: nothing new, nothing changed. The
    # update modes replace the pipeline's tests on the way, and the
    # scenarios keep their proof.
    for mode <- [:create_only, :update_existing, :overwrite_all] do
      {again, results} = import!(zip, ctx.target, mode, actor: ctx.target_admin)
      assert again.summary.specs == %{create: 0, update: 0, skip: 1}, inspect(mode)
      assert results.specs.unchanged == 1, inspect({mode, results.specs})
      assert results.specs.warnings == []
      assert scenarios(view!(ctx.target, ctx.target_admin)) == scenarios(view)
    end
  end

  describe "the landscape" do
    setup ctx do
      source = ctx.source.id
      {:ok, erp} = Systems.create(source, ctx.admin, %{key: "erp", name: "ERP"})
      {:ok, _} = Library.link(source, ctx.admin, ctx.spec.id, :system, erp.id, role: "receives")
      [crm] = for %{name: "CRM"} = system <- view!(ctx.source, ctx.admin).systems, do: system

      {:ok, _} =
        Library.set_flows(source, ctx.admin, ctx.spec.id, [
          %{
            name: "Create a quotation",
            does: "Creates it in the ERP",
            from: [crm.id],
            to: [erp.id],
            pipeline_id: ctx.pipeline.id
          },
          %{name: "Report", from: [erp.id], to: []}
        ])

      {:ok, _} =
        Library.set_data_rows(source, ctx.admin, ctx.spec.id, [
          %{what: "Quotation head", from: "CRM", to: "ERP", sensitivity: "Business"}
        ])

      :ok
    end

    defp landscape(view) do
      names = Map.new(view.systems, &{&1.id, &1.name})
      pipelines = Map.new(view.pipelines, &{&1.id, &1.name})

      flows =
        for flow <- view.flows do
          {flow["name"], Enum.map(flow["from"] || [], &names[&1]),
           Enum.map(flow["to"] || [], &names[&1]), pipelines[flow["pipeline_id"]]}
        end

      {flows, Enum.map(view.data_rows, &Map.delete(&1, "id"))}
    end

    test "flows travel with their systems by key and their pipeline by name, without ids", ctx do
      {:ok, %{specs: [doc]}} = SpecRecords.export(ctx.source.id)

      assert doc["flows"] == [
               %{
                 "name" => "Create a quotation",
                 "does" => "Creates it in the ERP",
                 "from" => ["crm"],
                 "to" => ["erp"],
                 "pipeline" => "quotations-to-erp"
               },
               %{"name" => "Report", "from" => ["erp"], "to" => []}
             ]

      assert doc["data_rows"] == [
               %{
                 "what" => "Quotation head",
                 "from" => "CRM",
                 "to" => "ERP",
                 "sensitivity" => "Business"
               }
             ]
    end

    test "they round trip, and a second import changes nothing", ctx do
      zip = export!(ctx.source)
      {_preview, results} = import!(zip, ctx.target, :create_only, actor: ctx.target_admin)
      assert results.specs.created == 1
      assert results.specs.warnings == []

      view = view!(ctx.target, ctx.target_admin)

      assert landscape(view) ==
               {[
                  {"Create a quotation", ["CRM"], ["ERP"], "quotations-to-erp"},
                  {"Report", ["ERP"], [], nil}
                ],
                [
                  %{
                    "what" => "Quotation head",
                    "from" => "CRM",
                    "to" => "ERP",
                    "sensitivity" => "Business"
                  }
                ]}

      assert landscape(view) == landscape(view!(ctx.source, ctx.admin))
      assert Enum.all?(view.flows ++ view.data_rows, &is_binary(&1["id"]))

      for mode <- [:update_existing, :overwrite_all] do
        {again, results} = import!(zip, ctx.target, mode, actor: ctx.target_admin)
        assert again.summary.specs == %{create: 0, update: 0, skip: 1}, inspect(mode)
        assert results.specs.unchanged == 1
        assert view!(ctx.target, ctx.target_admin).flows == view.flows
      end
    end

    test "Update existing replaces a flow of that name and keeps the others; Overwrite all keeps the file's",
         ctx do
      zip = export!(ctx.source)
      {_preview, _results} = import!(zip, ctx.target, :create_only, actor: ctx.target_admin)
      tenant = ctx.target.id
      admin = ctx.target_admin
      view = view!(ctx.target, admin)
      [create, report] = view.flows

      {:ok, _} =
        Library.put_flow(tenant, admin, view.spec.id, Map.put(create, "does", "Ours"))

      {:ok, local} = Library.put_flow(tenant, admin, view.spec.id, %{name: "Only here"}, 0)
      {:ok, _} = Library.put_data_row(tenant, admin, view.spec.id, %{what: "Only here"})

      {preview, results} = import!(zip, ctx.target, :update_existing, actor: admin)
      assert preview.summary.specs == %{create: 0, update: 1, skip: 0}
      assert results.specs.updated == 1

      updated = view!(ctx.target, admin)
      assert Enum.map(updated.flows, & &1["id"]) == [local["id"], create["id"], report["id"]]
      assert Enum.at(updated.flows, 1)["does"] == "Creates it in the ERP"
      assert Enum.map(updated.data_rows, & &1["what"]) == ["Quotation head", "Only here"]

      {_preview, results} = import!(zip, ctx.target, :overwrite_all, actor: admin)
      assert results.specs.updated == 1

      overwritten = view!(ctx.target, admin)
      assert Enum.map(overwritten.flows, & &1["id"]) == [create["id"], report["id"]]
      assert Enum.map(overwritten.data_rows, & &1["what"]) == ["Quotation head"]
    end

    test "a flow whose system the spec does not link is left out, one without its pipeline is planned",
         ctx do
      # The specs alone: the target has neither the systems nor the pipeline.
      zip = export!(ctx.source, :specs)
      {preview, results} = import!(zip, ctx.target, :create_only, actor: ctx.target_admin)
      assert results.specs.created == 1

      warnings = Enum.join(preview.warnings, "\n")

      assert warnings =~
               ~s(the flow "Create a quotation" is left out: it names a system the spec does not link)

      assert warnings =~ ~s(the flow "Report" is left out)
      assert Enum.join(results.specs.warnings, "\n") =~ ~s(the flow "Report" is left out)

      view = view!(ctx.target, ctx.target_admin)
      assert view.flows == []
      assert [%{"what" => "Quotation head"}] = view.data_rows

      # With the systems there and linked by the file, but no pipeline.
      {:ok, _} = Systems.create(ctx.target.id, ctx.target_admin, %{key: "crm", name: "CRM"})
      {:ok, _} = Systems.create(ctx.target.id, ctx.target_admin, %{key: "erp", name: "ERP"})

      {preview, results} = import!(zip, ctx.target, :update_existing, actor: ctx.target_admin)
      assert results.specs.updated == 1

      assert Enum.join(preview.warnings, "\n") =~
               ~s(the flow "Create a quotation" is written as planned: the pipeline "quotations-to-erp" is neither here nor in the file)

      view = view!(ctx.target, ctx.target_admin)

      assert {[{"Create a quotation", ["CRM"], ["ERP"], nil}, {"Report", ["ERP"], [], nil}], _} =
               landscape(view)
    end
  end

  test "a link or a test whose target is not there is left out with a warning", ctx do
    zip = export!(ctx.source, :specs)

    {preview, results} = import!(zip, ctx.target, :create_only, actor: ctx.target_admin)
    assert results.specs.created == 1
    assert length(results.specs.warnings) == 5

    warnings = Enum.join(preview.warnings, "\n")
    assert warnings =~ ~s(its link to the system "crm" is left out)
    assert warnings =~ ~s(its link to the pipeline "quotations-to-erp" is left out)
    assert warnings =~ ~s(its link to the API definition "Quotations API" is left out)
    assert warnings =~ ~s(the test "accepts a quotation" of pipeline "quotations-to-erp")
    assert warnings =~ ~s(the test "refuses an expired one" of pipeline "quotations-to-erp")

    view = view!(ctx.target, ctx.target_admin)
    assert view.participants == []
    assert view.pipelines == []
    assert view.api_definitions == []
    assert length(scenarios(view)) == 3
    assert Enum.all?(scenarios(view), fn {_h, _p, _t, tests} -> tests == [] end)

    # Again: still nothing to change, and the same warnings.
    {_preview, again} = import!(zip, ctx.target, :update_existing, actor: ctx.target_admin)
    assert again.specs.unchanged == 1
    assert length(again.specs.warnings) == 5

    # A pipeline of that name without the test: the link lands, the test
    # is named.
    pipeline!(ctx.target, "quotations-to-erp")
    {preview, results} = import!(zip, ctx.target, :update_existing, actor: ctx.target_admin)
    assert results.specs.updated == 1
    assert [%{name: "quotations-to-erp"}] = view!(ctx.target, ctx.target_admin).pipelines

    assert Enum.any?(preview.warnings, &(&1 =~ "the pipeline has no test of that name"))
    refute Enum.any?(preview.warnings, &(&1 =~ "its link to the pipeline"))
  end

  describe "a spec the tenant has" do
    setup ctx do
      tenant = ctx.target.id
      admin = ctx.target_admin

      # As a member: an import with no actor does not write a pipeline's tests.
      {:ok, _} = Importer.apply_import(export!(ctx.source), tenant, :create_only, actor: admin)
      view = view!(ctx.target, admin)

      # The target moves on: a summary of its own, a feature and a scenario
      # of its own, a question the source does not have, another system,
      # another test on a scenario, and its name in other letters.
      {:ok, _} =
        Library.update(tenant, admin, view.spec.id, %{name: "SALES quotations", summary: "Ours."})

      {:ok, _} = Library.add_feature(tenant, admin, view.spec.id, "Local")

      {:ok, _} =
        Library.add_scenario(tenant, admin, view.spec.id, %{feature: "Local", text: "Only here"})

      {:ok, _} =
        Library.add_scenario(tenant, admin, view.spec.id, %{
          feature: "Accepting",
          text: "Also only here",
          position: 0
        })

      {:ok, _} = Library.set_question(tenant, admin, scenario(view, @changed).scenario.id, "Why?")
      {:ok, erp} = Systems.create(tenant, admin, %{key: "erp", name: "ERP"})
      {:ok, _} = Library.link(tenant, admin, view.spec.id, :system, erp.id, role: "receives")

      [%{id: crm_id}] = view.participants
      {:ok, _} = Library.link(tenant, admin, view.spec.id, :system, crm_id, role: "looked_up")

      [refuses] = scenario(view, @expired).tests

      {:ok, _} =
        Library.link_test(tenant, admin, scenario(view, @accepts).scenario.id, refuses.id)

      :ok
    end

    test "Create only leaves it as it is", ctx do
      {preview, results} =
        import!(export!(ctx.source, :specs), ctx.target, :create_only, actor: ctx.target_admin)

      assert preview.summary.specs == %{create: 0, update: 0, skip: 1}
      assert results.specs.unchanged == 1

      view = view!(ctx.target, ctx.target_admin)
      assert view.spec.name == "SALES quotations"
      assert view.spec.summary == "Ours."
      assert scenario(view, "Only here")
    end

    test "Update existing brings it up to the file and removes nothing", ctx do
      zip = export!(ctx.source, :specs)
      {preview, results} = import!(zip, ctx.target, :update_existing, actor: ctx.target_admin)

      assert preview.summary.specs == %{create: 0, update: 1, skip: 0}
      assert results.specs.updated == 1
      assert results.specs.warnings == []

      view = view!(ctx.target, ctx.target_admin)
      assert view.spec.name == "Sales quotations"
      assert view.spec.summary == "An accepted quotation becomes a sales order."
      assert view.spec.features == ["Accepting", "Changing", "Empty", "Local"]

      # The file's scenarios first, in its order; the tenant's own after.
      assert Enum.map(scenarios(view), fn {feature, position, text, _tests} ->
               {feature, position, text}
             end) == [
               {"Accepting", 0, @accepts},
               {"Accepting", 1, @expired},
               {"Accepting", 2, "Also only here"},
               {"Changing", 0, @changed},
               {"Local", 0, "Only here"}
             ]

      # A value the file does not have is cleared; a system's role is the file's.
      assert scenario(view, @changed).scenario.question == nil

      assert Enum.sort_by(Enum.map(view.participants, &{&1.name, &1.role}), &elem(&1, 0)) ==
               [{"CRM", "sends"}, {"ERP", "receives"}]

      # The test only the tenant linked stays.
      assert Enum.map(scenario(view, @accepts).tests, & &1.name) ==
               ["accepts a quotation", "refuses an expired one"]

      {again, results} = import!(zip, ctx.target, :update_existing, actor: ctx.target_admin)
      assert again.summary.specs == %{create: 0, update: 0, skip: 1}
      assert results.specs.unchanged == 1
    end

    test "Overwrite all removes the scenarios, features, links and tests the file does not list",
         ctx do
      zip = export!(ctx.source, :specs)
      {preview, results} = import!(zip, ctx.target, :overwrite_all, actor: ctx.target_admin)

      assert preview.summary.specs == %{create: 0, update: 1, skip: 0}
      assert results.specs.updated == 1

      view = view!(ctx.target, ctx.target_admin)
      assert view.spec.features == ["Accepting", "Changing", "Empty"]

      assert scenarios(view) == [
               {"Accepting", 0, @accepts, [{"quotations-to-erp", "accepts a quotation"}]},
               {"Accepting", 1, @expired, [{"quotations-to-erp", "refuses an expired one"}]},
               {"Changing", 0, @changed, []}
             ]

      assert Enum.map(view.participants, &{&1.name, &1.role}) == [{"CRM", "sends"}]

      {again, results} = import!(zip, ctx.target, :overwrite_all, actor: ctx.target_admin)
      assert again.summary.specs == %{create: 0, update: 0, skip: 1}
      assert results.specs.unchanged == 1
    end

    test "an import of the pipelines alone keeps the scenarios' proof", ctx do
      before = scenarios(view!(ctx.target, ctx.target_admin))
      pipelines = Ash.read!(Pipeline, tenant: ctx.source.id, authorize?: false)

      {:ok, zip} =
        Archive.create_archive([], pipelines, ctx.source, include_settings: false)

      {:ok, results} =
        Importer.apply_import(zip, ctx.target.id, :overwrite_all, actor: ctx.target_admin)

      assert results.pipelines.failed == 0, inspect(results.pipelines)
      refute Map.has_key?(results, :specs)
      assert scenarios(view!(ctx.target, ctx.target_admin)) == before
    end
  end

  test "a version and a scenario's version travel, also onto a spec the tenant has", ctx do
    {:ok, %{specs: [doc]}} = SpecRecords.export(ctx.source.id)
    [first | rest] = doc["scenarios"]

    archive = fn doc ->
      {:ok, zip} =
        Archive.create_archive([], [], ctx.source,
          include_settings: false,
          intake_records: %{specs: [doc]}
        )

      zip
    end

    doc = doc |> Map.put("version", 3) |> Map.delete("links")
    doc = Map.put(doc, "scenarios", Enum.map([first | rest], &Map.delete(&1, "tests")))

    {_preview, results} = import!(archive.(doc), ctx.target, :create_only)
    assert results.specs.created == 1
    assert results.specs.warnings == []
    assert view!(ctx.target, ctx.target_admin).spec.version == 3

    # The file moves on: a release, and a scenario that came with it.
    doc =
      doc
      |> Map.put("version", 4)
      |> Map.update!("scenarios", fn scenarios ->
        List.update_at(scenarios, 2, &Map.put(&1, "added_in_version", 4))
      end)

    {preview, results} = import!(archive.(doc), ctx.target, :update_existing)
    assert preview.summary.specs == %{create: 0, update: 1, skip: 0}
    assert results.specs.updated == 1

    view = view!(ctx.target, ctx.target_admin)
    assert view.spec.version == 4
    assert scenario(view, @changed).scenario.added_in_version == 4
    assert scenario(view, @accepts).scenario.added_in_version == 1

    {again, _results} = import!(archive.(doc), ctx.target, :overwrite_all)
    assert again.summary.specs == %{create: 0, update: 0, skip: 1}
  end

  test "a spec without a name, and a second of the same name, are refused by name", ctx do
    {:ok, zip} =
      Archive.create_archive([], [], ctx.source,
        include_settings: false,
        intake_records: %{
          specs: [
            %{"name" => "Orders", "features" => ["A"]},
            %{"name" => "orders "},
            %{"summary" => "Nameless"},
            %{"name" => "Broken", "scenarios" => [%{"feature" => "A"}]}
          ]
        }
      )

    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :create_only)
    assert preview.summary.specs == %{create: 1, update: 0, skip: 3}
    assert Enum.any?(preview.warnings, &(&1 =~ "another spec of the file has this name"))
    assert Enum.any?(preview.warnings, &(&1 =~ "it has no name"))
    assert Enum.any?(preview.warnings, &(&1 =~ ~s(spec "Broken": a scenario of it has no text)))

    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :create_only)
    assert results.specs.created == 1
    assert results.specs.failed == 3
    assert length(results.specs.errors) == 3
    assert [spec] = Ash.read!(Spec, tenant: ctx.target.id, authorize?: false)
    assert String.downcase(spec.name) == "orders"
  end

  describe "who may import specs" do
    test "a member below developer has them skipped with a warning", ctx do
      viewer = member(ctx.target, "log_viewer")
      zip = export!(ctx.source, :specs)

      {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :create_only, actor: viewer)
      assert preview.summary.specs == %{create: 0, update: 0, skip: 1}
      refute Enum.any?(preview.changes, &(&1.resource_type == "spec"))

      assert "the specs are left out: writing them needs the tenant admin or developer role" in preview.warnings

      {:ok, results} = Importer.apply_import(zip, ctx.target.id, :create_only, actor: viewer)
      assert results.specs.skipped == 1
      assert results.specs.created == 0

      assert results.specs.warnings ==
               ["the specs are left out: writing them needs the tenant admin or developer role"]

      assert Ash.read!(Spec, tenant: ctx.target.id, authorize?: false) == []
    end

    test "a developer writes them, in their own name", ctx do
      tester = member(ctx.target, "developer")

      {_preview, results} =
        import!(export!(ctx.source, :specs), ctx.target, :create_only, actor: tester)

      assert results.specs.created == 1
      [spec] = Ash.read!(Spec, tenant: ctx.target.id, authorize?: false)

      [version] =
        Spec.Version
        |> Ash.Query.filter(version_source_id == ^spec.id)
        |> Ash.read!(tenant: ctx.target.id, authorize?: false)

      assert version.user_id == tester.id
    end
  end

  test "`include_specs: false` leaves the specs out of the preview and the import", ctx do
    zip = export!(ctx.source, :specs)

    {:ok, preview} =
      Importer.validate(zip, ctx.target.id, mode: :create_only, include_specs: false)

    refute Map.has_key?(preview.summary, :specs)
    # The page still offers the tick.
    assert :specs in preview.work_groups

    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :create_only, include_specs: false)
    refute Map.has_key?(results, :specs)
    assert Ash.read!(Spec, tenant: ctx.target.id, authorize?: false) == []
  end

  test "a version 28 archive, which has no specs, still imports", ctx do
    {:ok, zip} = Archive.create_archive([], [], ctx.source, include_settings: false)
    {:ok, contents} = Archive.extract_archive(zip)
    assert contents.specs == []

    {:ok, entries} = :zip.unzip(zip, [:memory])

    entries =
      Enum.map(entries, fn
        {~c"meta.yaml", yaml} ->
          {~c"meta.yaml", String.replace(yaml, ~r/format_version: 30/, "format_version: 28")}

        entry ->
          entry
      end)

    {:ok, {_name, older}} = :zip.create(~c"export.zip", entries, [:memory])
    {:ok, %{meta: %{"format_version" => 28}}} = Archive.extract_archive(older)

    assert {:ok, preview} = Importer.validate(older, ctx.target.id, mode: :create_only)
    assert preview.valid, inspect(preview.errors)
    refute Map.has_key?(preview.summary, :specs)
  end

  describe "the MCP tools" do
    defp run(action, args, tenant, actor) do
      VersionTools
      |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
      |> Ash.run_action()
    end

    test "export_all carries the specs, and the import tools leave out a group named", ctx do
      source_key = TestHelpers.member_with_key(ctx.source, :tenant_admin)
      target_key = TestHelpers.member_with_key(ctx.target, :tenant_admin)

      assert {:ok, %{data: data}} = run(:export_all, %{}, ctx.source, source_key)
      {:ok, contents} = Archive.extract_archive(Base.decode64!(data))
      assert [%{"name" => "Sales quotations"}] = contents.specs

      args = %{data: data, mode: "create_only", leave_out_groups: ["settings"]}

      assert {:ok, without} =
               run(
                 :import_validate,
                 %{args | leave_out_groups: ["settings", "specs"]},
                 ctx.target,
                 target_key
               )

      assert {:error, error} =
               run(
                 :import_validate,
                 %{args | leave_out_groups: ["proxy_users"]},
                 ctx.target,
                 target_key
               )

      assert inspect(error) =~ "proxy_users"

      refute Map.has_key?(without.summary, :specs)

      assert {:ok, preview} = run(:import_validate, args, ctx.target, target_key)
      assert preview.summary.specs == %{create: 1, update: 0, skip: 0}

      assert {:ok, _results} = run(:import_apply, args, ctx.target, target_key)

      assert [%{name: "Sales quotations"}] =
               Ash.read!(Spec, tenant: ctx.target.id, authorize?: false)
    end
  end
end
