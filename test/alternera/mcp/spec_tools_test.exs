defmodule Alternera.Mcp.SpecToolsTest do
  @moduledoc """
  The specs' MCP tools: the same operations and the same access rules as
  the Specs pages, run as the key's user. A tenant admin and a developer
  write, a log viewer reads, a key caps its user, and what is named by
  name is found within the tenant or refused.
  """

  use Alternera.DataCase, async: true

  import Alternera.SpecsFixtures

  alias Alternera.Landscape.Systems
  alias Alternera.Mcp.SpecTools
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Specs.Library
  alias Alternera.TestHelpers

  @document [
    %{
      "name" => "Accepting",
      "scenarios" => [
        %{
          "text" => "An accepted quotation becomes a sales order",
          "given" => ["a quotation in the CRM"],
          "when" => "it is accepted",
          "then" => ["the ERP has a sales order"]
        },
        %{"text" => "A quotation without lines is refused"}
      ]
    },
    %{"name" => "Changing", "scenarios" => []}
  ]

  setup do
    tenant = TestHelpers.create_tenant()
    {:ok, tenant: tenant, actor: TestHelpers.member_with_key(tenant, :tenant_admin)}
  end

  defp run(action, args, ctx, actor \\ nil) do
    SpecTools
    |> Ash.ActionInput.for_action(action, args, actor: actor || ctx.actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  defp spec!(ctx, name \\ "Sales quotations") do
    {:ok, spec} =
      run(
        :save_spec,
        %{name: name, summary: "A quotation becomes an order.", features: @document},
        ctx
      )

    spec
  end

  defp scenarios(spec), do: Enum.flat_map(spec.features, & &1.scenarios)
  defp texts(spec), do: Enum.map(scenarios(spec), & &1.text)

  defp message({:error, error}), do: Exception.message(error)

  describe "reading" do
    test "list_specs gives summary, links and counts by proof", ctx do
      spec = spec!(ctx)
      pipeline = pipeline!(ctx.tenant, "quotations")
      {:ok, _} = Systems.create(ctx.tenant.id, ctx.actor, %{key: "crm", name: "CRM"}, [])

      {:ok, _} =
        run(:link_spec, %{spec: spec.id, kind: :system, target: "crm", role: "sends"}, ctx)

      {:ok, _} = run(:link_spec, %{spec: spec.id, kind: :pipeline, target: "quotations"}, ctx)

      assert {:ok, %{count: 1, specs: [listed]}} = run(:list_specs, %{}, ctx)

      assert %{
               id: id,
               name: "Sales quotations",
               summary: "A quotation becomes an order.",
               participants: [%{name: "CRM", role: "sends", exists: true}],
               pipelines: [%{id: pipeline_id, name: "quotations"}],
               api_definitions: [],
               scenarios: %{
                 no_test: 2,
                 proven: 0,
                 failing: 0,
                 cannot_run: 0,
                 not_run: 0,
                 question: 0
               }
             } = listed

      assert id == spec.id
      assert pipeline_id == pipeline.id
      refute Map.has_key?(listed, :features)
    end

    test "get_spec by id or exact name, as the brief by default and as json with ids", ctx do
      spec = spec!(ctx)

      assert {:ok, %{id: id, name: "Sales quotations", brief: brief}} =
               run(:get_spec, %{spec: "Sales quotations"}, ctx)

      assert id == spec.id
      assert {:ok, view} = Library.get(ctx.tenant.id, ctx.actor, spec.id)
      assert brief == Library.brief(view)
      assert brief =~ "- An accepted quotation becomes a sales order [untested]"
      refute brief =~ spec.id

      assert {:ok, %{brief: ^brief}} = run(:get_spec, %{spec: spec.id, format: "brief"}, ctx)

      assert {:ok,
              %{features: [%{name: "Accepting", scenarios: [first, _]}, %{name: "Changing"}]}} =
               run(:get_spec, %{spec: "sales QUOTATIONS", format: "json"}, ctx)

      assert %{
               id: <<_::binary-size(36)>>,
               text: "An accepted quotation becomes a sales order",
               given: ["a quotation in the CRM"],
               when: "it is accepted",
               then: ["the ERP has a sales order"],
               question: nil,
               proof: :no_test,
               tests: []
             } = first

      assert {:error, _} = run(:get_spec, %{spec: spec.id, format: "yaml"}, ctx)
    end

    test "a name nobody has is refused; a name is found whatever its case", ctx do
      spec!(ctx, "Orders")

      assert message(run(:get_spec, %{spec: "Invoices"}, ctx)) =~ "No spec has the id or name"
      assert {:ok, %{name: "Orders"}} = run(:get_spec, %{spec: " ORDERS "}, ctx)

      # Two specs cannot share a name, whatever its case (the resource
      # refuses the second), so a spec's name never fits two.
      assert message(run(:save_spec, %{name: "orders"}, ctx)) =~ "another spec"
    end

    test "another tenant's spec is not found, by id or by name", ctx do
      spec = spec!(ctx)
      other = TestHelpers.create_tenant()
      outsider = %{tenant: other, actor: TestHelpers.member_with_key(other, :tenant_admin)}

      assert {:ok, %{count: 0}} = run(:list_specs, %{}, outsider)
      assert message(run(:get_spec, %{spec: spec.id}, outsider)) =~ "No spec has"
      assert message(run(:get_spec, %{spec: "Sales quotations"}, outsider)) =~ "No spec has"

      [scenario | _] = scenarios(spec)

      assert {:error, _} =
               run(:save_spec_scenario, %{scenario: scenario.id, text: "Taken over"}, outsider)

      assert {:error, _} = run(:remove_spec_scenario, %{scenario: scenario.id}, outsider)
      assert texts(elem(run(:get_spec, %{spec: spec.id, format: "json"}, ctx), 1)) == texts(spec)
    end
  end

  describe "save_spec" do
    test "creates a spec from a document and returns it with ids", ctx do
      spec = spec!(ctx)

      assert %{name: "Sales quotations", features: [%{name: "Accepting"}, %{name: "Changing"}]} =
               spec

      assert texts(spec) == [
               "An accepted quotation becomes a sales order",
               "A quotation without lines is refused"
             ]

      assert message(run(:save_spec, %{features: @document}, ctx)) =~ "name"
    end

    test "an update keeps what the document leaves out, matches by id and by text", ctx do
      spec = spec!(ctx)
      [first, second] = scenarios(spec)

      assert {:ok, updated} =
               run(
                 :save_spec,
                 %{
                   spec: "Sales quotations",
                   features: [
                     %{
                       "name" => "Accepting",
                       "scenarios" => [
                         %{"id" => first.id, "text" => "An accepted quotation becomes an order"},
                         %{"text" => "A quotation in another currency is converted"}
                       ]
                     }
                   ]
                 },
                 ctx
               )

      assert updated.id == spec.id
      assert updated.summary == "A quotation becomes an order."
      assert Enum.map(updated.features, & &1.name) == ["Accepting", "Changing"]

      assert texts(updated) == [
               "An accepted quotation becomes an order",
               "A quotation in another currency is converted",
               "A quotation without lines is refused"
             ]

      # The same scenario, changed: its id and its Given stay.
      assert [%{id: id, given: ["a quotation in the CRM"]} | _] = scenarios(updated)
      assert id == first.id
      assert Enum.any?(scenarios(updated), &(&1.id == second.id))

      # The same text sent again is the same scenario.
      assert {:ok, again} =
               run(
                 :save_spec,
                 %{
                   spec: spec.id,
                   features: [
                     %{
                       "name" => "Accepting",
                       "scenarios" => [%{"text" => "A quotation without lines is refused"}]
                     }
                   ]
                 },
                 ctx
               )

      assert length(scenarios(again)) == 3
    end

    test "replace makes the document the whole spec; links stay", ctx do
      spec = spec!(ctx)
      pipeline!(ctx.tenant, "quotations")
      {:ok, _} = run(:link_spec, %{spec: spec.id, kind: :pipeline, target: "quotations"}, ctx)

      assert {:ok, replaced} =
               run(
                 :save_spec,
                 %{
                   spec: spec.id,
                   name: "Quotations",
                   replace: true,
                   features: [
                     %{
                       "name" => "Accepting",
                       "scenarios" => [%{"text" => "A quotation without lines is refused"}]
                     }
                   ]
                 },
                 ctx
               )

      assert replaced.name == "Quotations"
      assert Enum.map(replaced.features, & &1.name) == ["Accepting"]
      assert texts(replaced) == ["A quotation without lines is refused"]
      assert [%{name: "quotations"}] = replaced.pipelines
    end

    test "an id that is not a scenario of the spec refuses the whole document", ctx do
      spec = spec!(ctx)

      assert {:error, _} =
               run(
                 :save_spec,
                 %{
                   spec: spec.id,
                   features: [
                     %{
                       "name" => "New",
                       "scenarios" => [%{"id" => Ecto.UUID.generate(), "text" => "Nothing"}]
                     }
                   ]
                 },
                 ctx
               )

      assert {:ok, %{features: features}} = run(:get_spec, %{spec: spec.id, format: "json"}, ctx)
      assert Enum.map(features, & &1.name) == ["Accepting", "Changing"]
    end
  end

  describe "scenarios" do
    test "save_spec_scenario adds one under a feature, at a place", ctx do
      spec = spec!(ctx)

      assert {:ok, %{id: id, feature: "Accepting", position: 0, then: ["an order"]}} =
               run(
                 :save_spec_scenario,
                 %{
                   spec: "Sales quotations",
                   feature: "Accepting",
                   text: "A first scenario",
                   then: ["an order"],
                   position: 0
                 },
                 ctx
               )

      {:ok, read} = run(:get_spec, %{spec: spec.id, format: "json"}, ctx)
      assert hd(texts(read)) == "A first scenario"
      assert hd(scenarios(read)).id == id

      assert {:error, _} =
               run(:save_spec_scenario, %{spec: spec.id, feature: "Nowhere", text: "Lost"}, ctx)

      assert message(run(:save_spec_scenario, %{spec: spec.id, text: "No feature"}, ctx)) =~
               "spec, feature and text"
    end

    test "save_spec_scenario changes what is given and leaves the rest; moves it", ctx do
      spec = spec!(ctx)
      [first, _second] = scenarios(spec)

      assert {:ok, %{text: "Accepted means ordered", given: ["a quotation in the CRM"]}} =
               run(
                 :save_spec_scenario,
                 %{scenario: first.id, text: "Accepted means ordered"},
                 ctx
               )

      assert {:ok, %{feature: "Changing", position: 0, text: "Accepted means ordered"}} =
               run(:save_spec_scenario, %{scenario: first.id, feature: "Changing"}, ctx)

      assert {:ok, %{when: "it is signed", feature: "Accepting"}} =
               run(
                 :save_spec_scenario,
                 %{scenario: first.id, when: "it is signed", feature: "Accepting", position: 1},
                 ctx
               )

      {:ok, read} = run(:get_spec, %{spec: spec.id, format: "json"}, ctx)
      assert texts(read) == ["A quotation without lines is refused", "Accepted means ordered"]

      assert message(run(:save_spec_scenario, %{scenario: first.id}, ctx)) =~
               "Give what to change"
    end

    test "remove_spec_scenario deletes it", ctx do
      spec = spec!(ctx)
      [first, second] = scenarios(spec)

      assert {:ok, %{removed: true}} = run(:remove_spec_scenario, %{scenario: first.id}, ctx)
      {:ok, read} = run(:get_spec, %{spec: spec.id, format: "json"}, ctx)
      assert Enum.map(scenarios(read), & &1.id) == [second.id]

      assert {:error, _} = run(:remove_spec_scenario, %{scenario: first.id}, ctx)
    end

    test "ask_about_spec_scenario sets the question, and an empty one clears it", ctx do
      spec = spec!(ctx)
      [first | _] = scenarios(spec)

      assert {:ok, %{question: "Which currency?"}} =
               run(
                 :ask_about_spec_scenario,
                 %{scenario: first.id, question: "Which currency?"},
                 ctx
               )

      assert {:ok, %{brief: brief}} = run(:get_spec, %{spec: spec.id}, ctx)
      assert brief =~ "[question]"
      assert brief =~ "Question: Which currency?"

      assert {:ok, %{specs: [%{scenarios: %{question: 1}}]}} = run(:list_specs, %{}, ctx)

      assert {:ok, %{question: nil}} =
               run(:ask_about_spec_scenario, %{scenario: first.id, question: ""}, ctx)

      assert {:ok, %{specs: [%{scenarios: %{question: 0}}]}} = run(:list_specs, %{}, ctx)
    end
  end

  describe "links" do
    test "a system by key or name with its role, a pipeline and an API definition by name",
         ctx do
      spec = spec!(ctx)

      {:ok, crm} =
        Systems.create(ctx.tenant.id, ctx.actor, %{key: "crm", name: "Customer CRM"}, [])

      pipeline = pipeline!(ctx.tenant, "quotations")

      {:ok, definition} =
        ApiDefinition.create(
          %{
            tenant_id: ctx.tenant.id,
            name: "Quotations API",
            namespace: "quotations",
            document: %{
              "openapi" => "3.1.0",
              "info" => %{"title" => "Quotations", "version" => "1"},
              "paths" => %{}
            }
          },
          actor: ctx.actor,
          tenant: ctx.tenant.id
        )

      assert {:ok, %{linked: true, kind: :system, id: id, role: "sends"}} =
               run(:link_spec, %{spec: spec.id, kind: :system, target: "crm", role: "sends"}, ctx)

      assert id == crm.id

      # Again, by name: the same link, its role changed.
      assert {:ok, %{id: ^id, role: "receives"}} =
               run(
                 :link_spec,
                 %{spec: spec.name, kind: :system, target: "customer crm", role: "receives"},
                 ctx
               )

      assert {:ok, %{kind: :pipeline}} =
               run(:link_spec, %{spec: spec.id, kind: :pipeline, target: pipeline.id}, ctx)

      assert {:ok, %{kind: :api_definition}} =
               run(
                 :link_spec,
                 %{spec: spec.id, kind: :api_definition, target: "Quotations API"},
                 ctx
               )

      assert {:ok,
              %{
                participants: [%{name: "Customer CRM", role: "receives"}],
                pipelines: [%{name: "quotations"}],
                api_definitions: [%{id: definition_id}]
              }} = run(:get_spec, %{spec: spec.id, format: "json"}, ctx)

      assert definition_id == definition.id

      assert message(run(:link_spec, %{spec: spec.id, kind: :pipeline, target: "nothing"}, ctx)) =~
               "No pipeline has the id or name"

      assert {:error, _} = run(:link_spec, %{spec: spec.id, kind: :test, target: "x"}, ctx)

      assert {:ok, %{unlinked: true, scenarios: []}} =
               run(:unlink_spec, %{spec: spec.id, kind: :system, target: "Customer CRM"}, ctx)

      assert message(run(:unlink_spec, %{spec: spec.id, kind: :system, target: "crm"}, ctx)) =~
               "No system of the spec"
    end

    test "two pipelines of one name are refused until one is named by id", ctx do
      spec = spec!(ctx)
      one = pipeline!(ctx.tenant, "orders")
      _two = pipeline!(ctx.tenant, "Orders")

      refused = message(run(:link_spec, %{spec: spec.id, kind: :pipeline, target: "ORDERS"}, ctx))
      assert refused =~ ~s(2 pipelines are named "ORDERS")
      assert refused =~ one.id

      assert {:ok, %{id: id}} =
               run(:link_spec, %{spec: spec.id, kind: :pipeline, target: one.id}, ctx)

      assert id == one.id
    end

    test "a test is linked by name among the spec's pipelines, and proves the scenario", ctx do
      spec = spec!(ctx)
      [first | _] = scenarios(spec)
      pipeline = pipeline!(ctx.tenant, "quotations")
      elsewhere = pipeline!(ctx.tenant, "invoices")
      test = pipeline_test!(pipeline, "accepts a quotation")
      pipeline_test!(elsewhere, "sends an invoice")
      result!(test, :passed)

      {:ok, _} = run(:link_spec, %{spec: spec.id, kind: :pipeline, target: "quotations"}, ctx)

      assert message(
               run(:link_scenario_test, %{scenario: first.id, test: "sends an invoice"}, ctx)
             ) =~ "No pipeline test of the spec's pipelines"

      assert {:ok, %{linked: true, test_id: test_id}} =
               run(:link_scenario_test, %{scenario: first.id, test: "accepts a quotation"}, ctx)

      assert test_id == test.id

      assert {:ok, %{features: [%{scenarios: [%{proof: :proven, tests: [linked]} | _]} | _]}} =
               run(:get_spec, %{spec: spec.id, format: "json"}, ctx)

      assert %{
               id: ^test_id,
               name: "accepts a quotation",
               pipeline: "quotations",
               outcome: :passed
             } =
               linked

      assert {:ok, %{unlinked: true}} =
               run(:unlink_scenario_test, %{scenario: first.id, test: test.id}, ctx)

      assert message(
               run(:unlink_scenario_test, %{scenario: first.id, test: "accepts a quotation"}, ctx)
             ) =~ "No test linked to the scenario"

      assert message(
               run(:link_scenario_test, %{scenario: Ecto.UUID.generate(), test: test.id}, ctx)
             ) =~ "No scenario has the id"
    end

    test "unlinking a pipeline whose tests prove scenarios asks first, then takes them", ctx do
      spec = spec!(ctx)
      [first, second] = scenarios(spec)
      pipeline = pipeline!(ctx.tenant, "quotations")
      test = pipeline_test!(pipeline, "accepts a quotation")

      {:ok, _} = run(:link_spec, %{spec: spec.id, kind: :pipeline, target: "quotations"}, ctx)
      {:ok, _} = run(:link_scenario_test, %{scenario: first.id, test: test.id}, ctx)

      assert {:ok, asked} =
               run(:unlink_spec, %{spec: spec.id, kind: :pipeline, target: "quotations"}, ctx)

      assert %{unlinked: false, needs_confirm: true, note: note, scenarios: [losing]} = asked
      assert note =~ "confirm true"
      assert note =~ "1 of them would be left without proof"

      assert losing == %{
               scenario_id: first.id,
               text: first.text,
               tests_taken: 1,
               tests_left: 0,
               loses_proof: true
             }

      # Nothing was taken.
      assert {:ok, %{pipelines: [_], features: [%{scenarios: [%{tests: [_]} | _]} | _]}} =
               run(:get_spec, %{spec: spec.id, format: "json"}, ctx)

      assert {:ok, %{unlinked: true, scenarios: [%{scenario_id: taken, loses_proof: true}]}} =
               run(
                 :unlink_spec,
                 %{spec: spec.id, kind: :pipeline, target: "quotations", confirm: true},
                 ctx
               )

      assert taken == first.id

      assert {:ok, %{pipelines: [], features: [%{scenarios: [%{tests: []}, %{id: kept}]} | _]}} =
               run(:get_spec, %{spec: spec.id, format: "json"}, ctx)

      assert kept == second.id
    end

    test "a pipeline that proves nothing is unlinked at once", ctx do
      spec = spec!(ctx)
      pipeline!(ctx.tenant, "quotations")
      {:ok, _} = run(:link_spec, %{spec: spec.id, kind: :pipeline, target: "quotations"}, ctx)

      assert {:ok, %{unlinked: true, scenarios: []}} =
               run(:unlink_spec, %{spec: spec.id, kind: :pipeline, target: "quotations"}, ctx)
    end
  end

  describe "the landscape" do
    setup ctx do
      spec = spec!(ctx)
      {:ok, crm} = Systems.create(ctx.tenant.id, ctx.actor, %{key: "crm", name: "CRM"}, [])
      {:ok, erp} = Systems.create(ctx.tenant.id, ctx.actor, %{key: "erp", name: "ERP"}, [])
      {:ok, queue} = Systems.create(ctx.tenant.id, ctx.actor, %{key: "mq", name: "Queue"}, [])
      pipeline = pipeline!(ctx.tenant, "quotations")

      for {target, role} <- [{"crm", "sends"}, {"erp", "receives"}, {"mq", "between"}] do
        {:ok, _} =
          run(:link_spec, %{spec: spec.id, kind: :system, target: target, role: role}, ctx)
      end

      %{spec: spec, crm: crm, erp: erp, queue: queue, pipeline: pipeline}
    end

    test "a system's role is one of the six", ctx do
      refused =
        message(
          run(:link_spec, %{spec: ctx.spec.id, kind: :system, target: "crm", role: "asks"}, ctx)
        )

      assert refused =~
               "asks is not one of sends, receives, sends_receives, looked_up, between, other"
    end

    test "a flow is saved with its systems by name and its pipeline, changed and removed", ctx do
      assert {:ok, flow} =
               run(
                 :save_spec_flow,
                 %{
                   spec: ctx.spec.name,
                   name: "Create a quotation",
                   does: "Creates it in the ERP",
                   from: ["crm"],
                   to: ["ERP"],
                   comes_through: "Queue",
                   pipeline: "quotations"
                 },
                 ctx
               )

      assert %{
               "id" => id,
               "name" => "Create a quotation",
               "from" => [from],
               "to" => [to],
               "comes_through" => through,
               "pipeline_id" => pipeline_id,
               "path" => "CRM → Queue → Alternera → ERP",
               "state" => "named"
             } = flow

      assert {from, to, through, pipeline_id} ==
               {ctx.crm.id, ctx.erp.id, ctx.queue.id, ctx.pipeline.id}

      # What is left out stays; an empty text clears.
      assert {:ok, changed} =
               run(
                 :save_spec_flow,
                 %{
                   spec: ctx.spec.id,
                   flow: "create a quotation",
                   comes_through: "",
                   pipeline: ""
                 },
                 ctx
               )

      assert %{"id" => ^id, "does" => "Creates it in the ERP", "state" => "not_built"} = changed
      assert changed["path"] == "CRM → Alternera → ERP"
      refute Map.has_key?(changed, "comes_through")

      assert {:ok, %{flows: [%{"id" => ^id, "path" => _}], data_rows: []}} =
               run(:get_spec, %{spec: ctx.spec.id, format: "json"}, ctx)

      assert {:ok, %{brief: brief}} = run(:get_spec, %{spec: ctx.spec.id}, ctx)
      assert brief =~ "- Flow Create a quotation: CRM → Alternera → ERP (planned)"

      assert message(run(:save_spec_flow, %{spec: ctx.spec.id, name: "X", from: ["wms"]}, ctx)) =~
               "No system of the spec has the id or name"

      # A linked system by its key; one the spec does not link to is named as such.
      assert {:ok, %{"from" => from}} =
               run(:save_spec_flow, %{spec: ctx.spec.id, flow: id, from: [ctx.crm.key]}, ctx)

      assert from == [ctx.crm.id]

      {:ok, other} =
        Systems.create(ctx.tenant.id, ctx.actor, %{key: "wms-1", name: "Warehouse"}, [])

      assert message(
               run(:save_spec_flow, %{spec: ctx.spec.id, name: "X", from: [other.key]}, ctx)
             ) =~ "is not linked to the spec: link_spec first"

      assert message(run(:save_spec_flow, %{spec: ctx.spec.id, does: "Nothing"}, ctx)) =~
               "Give name to add a flow"

      assert {:ok, %{removed: true, flow_id: ^id}} =
               run(:remove_spec_flow, %{spec: ctx.spec.id, flow: id}, ctx)

      assert message(run(:remove_spec_flow, %{spec: ctx.spec.id, flow: id}, ctx)) =~
               "No flow of the spec has the id or name"
    end

    test "a data row is saved, changed and removed", ctx do
      assert {:ok, %{"id" => id, "what" => "Quotation head", "from" => "CRM"}} =
               run(
                 :save_spec_data,
                 %{spec: ctx.spec.id, what: "Quotation head", from: "CRM", to: "ERP"},
                 ctx
               )

      assert {:ok, %{"id" => ^id, "to" => "ERP", "sensitivity" => "Business"} = changed} =
               run(
                 :save_spec_data,
                 %{spec: ctx.spec.id, data: "quotation head", sensitivity: "Business", from: ""},
                 ctx
               )

      refute Map.has_key?(changed, "from")

      assert {:ok, %{data_rows: [%{"id" => ^id}]}} =
               run(:get_spec, %{spec: ctx.spec.id, format: "json"}, ctx)

      assert {:ok, %{removed: true, data_id: ^id}} =
               run(:remove_spec_data, %{spec: ctx.spec.id, data: "Quotation head"}, ctx)

      assert {:ok, %{data_rows: []}} = run(:get_spec, %{spec: ctx.spec.id, format: "json"}, ctx)
    end

    test "unlinking a system that flows and data use asks first, then takes them", ctx do
      {:ok, %{"id" => flow_id}} =
        run(
          :save_spec_flow,
          %{spec: ctx.spec.id, name: "Create", from: ["CRM"], to: ["ERP"]},
          ctx
        )

      {:ok, %{"id" => data_id}} =
        run(:save_spec_data, %{spec: ctx.spec.id, what: "Head", from: "CRM", to: "ERP"}, ctx)

      assert {:ok, asked} =
               run(:unlink_spec, %{spec: ctx.spec.id, kind: :system, target: "crm"}, ctx)

      assert %{unlinked: false, needs_confirm: true, note: note, scenarios: []} = asked
      assert asked.flows == [%{id: flow_id, name: "Create"}]
      assert asked.data_rows == [%{id: data_id, what: "Head"}]
      assert note =~ "removes 1 flow(s) that name it and 1 data row(s)"
      assert note =~ "confirm true"

      assert {:ok, %{participants: [_, _, _], flows: [_], data_rows: [_]}} =
               run(:get_spec, %{spec: ctx.spec.id, format: "json"}, ctx)

      # A system nothing uses goes at once.
      assert {:ok, %{unlinked: true, scenarios: []} = gone} =
               run(:unlink_spec, %{spec: ctx.spec.id, kind: :system, target: "Queue"}, ctx)

      refute Map.has_key?(gone, :flows)

      assert {:ok, %{unlinked: true, flows: [%{id: ^flow_id}], data_rows: [%{id: ^data_id}]}} =
               run(
                 :unlink_spec,
                 %{spec: ctx.spec.id, kind: :system, target: "crm", confirm: true},
                 ctx
               )

      assert {:ok, %{participants: [%{name: "ERP"}], flows: [], data_rows: []}} =
               run(:get_spec, %{spec: ctx.spec.id, format: "json"}, ctx)
    end

    test "a reader may not write the landscape", ctx do
      reader = TestHelpers.member_with_key(ctx.tenant, :log_viewer)

      for {action, args} <- [
            save_spec_flow: %{spec: ctx.spec.id, name: "X"},
            remove_spec_flow: %{spec: ctx.spec.id, flow: "X"},
            save_spec_data: %{spec: ctx.spec.id, what: "X"},
            remove_spec_data: %{spec: ctx.spec.id, data: "X"}
          ] do
        assert {:error, %Ash.Error.Forbidden{}} = run(action, args, ctx, reader)
      end
    end
  end

  # What one person writes with less than a second between is one entry of
  # the history (`Specs.History`: the versions carry no transaction id), so
  # two changes that must read as two entries are a second apart.
  defp next_entry, do: Process.sleep(1_050)

  describe "history" do
    test "get_spec_history lists what changed, newest first, with the wording", ctx do
      spec = spec!(ctx)
      [first | _] = scenarios(spec)
      next_entry()

      {:ok, _} =
        run(:save_spec_scenario, %{scenario: first.id, text: "Accepted means ordered"}, ctx)

      assert {:ok, %{spec_id: id, count: count, entries: [newest | _] = entries}} =
               run(:get_spec_history, %{spec: "Sales quotations"}, ctx)

      assert id == spec.id
      assert count == length(entries)
      assert count >= 2

      assert %{id: entry_id, at: %DateTime{}, who: who, undoable: true, changes: [change]} =
               newest

      assert is_binary(entry_id) and is_binary(who)

      assert %{
               what: what,
               before: "An accepted quotation becomes a sales order",
               after: "Accepted means ordered"
             } = change

      assert is_binary(what)
      # Only what a reader needs: nothing of what an undo works from.
      refute Map.has_key?(change, :data)
      refute Map.has_key?(change, :kind)

      assert {:ok, %{count: 1, entries: [%{id: ^entry_id}]}} =
               run(:get_spec_history, %{spec: spec.id, limit: 1}, ctx)

      reader = TestHelpers.member_with_key(ctx.tenant, :log_viewer)
      assert {:ok, %{count: ^count}} = run(:get_spec_history, %{spec: spec.id}, ctx, reader)
    end

    test "undo_spec_change puts an entry back; one that no longer fits is refused in words",
         ctx do
      spec = spec!(ctx)
      [first | _] = scenarios(spec)
      next_entry()

      {:ok, _} =
        run(:save_spec_scenario, %{scenario: first.id, text: "Accepted means ordered"}, ctx)

      {:ok, %{entries: [%{id: reworded} | _]}} = run(:get_spec_history, %{spec: spec.id}, ctx)
      next_entry()

      {:ok, _} = run(:save_spec_scenario, %{scenario: first.id, text: "Changed again"}, ctx)

      # The scenario was changed again since: nothing is put back.
      assert {:error, error} = run(:undo_spec_change, %{spec: spec.id, entry: reworded}, ctx)
      assert is_binary(Exception.message(error))
      {:ok, read} = run(:get_spec, %{spec: spec.id, format: "json"}, ctx)
      assert hd(texts(read)) == "Changed again"

      {:ok, %{entries: [%{id: latest} | _]}} = run(:get_spec_history, %{spec: spec.id}, ctx)

      assert {:ok, %{undone: true, notes: notes, put_back: [%{after: "Changed again"}]}} =
               run(:undo_spec_change, %{spec: spec.name, entry: latest}, ctx)

      assert is_list(notes)
      {:ok, read} = run(:get_spec, %{spec: spec.id, format: "json"}, ctx)
      assert hd(texts(read)) == "Accepted means ordered"

      assert message(run(:undo_spec_change, %{spec: spec.id, entry: "nothing"}, ctx)) =~
               "history has no entry"
    end
  end

  describe "the words a person reads" do
    test "a refusal names the feature", ctx do
      spec = spec!(ctx)

      refused =
        message(run(:save_spec_scenario, %{spec: spec.id, feature: "Nowhere", text: "Lost"}, ctx))

      assert refused =~ "feature is not one of the spec's features"
      refute refused =~ ~r/heading|topic/
    end

    test "a scenario's wording and feature are saved together or not at all", ctx do
      spec = spec!(ctx)
      [first | _] = scenarios(spec)

      assert {:error, _} =
               run(
                 :save_spec_scenario,
                 %{scenario: first.id, text: "Reworded", feature: "Nowhere"},
                 ctx
               )

      {:ok, read} = run(:get_spec, %{spec: spec.id, format: "json"}, ctx)
      assert texts(read) == texts(spec)

      other = Enum.at(spec.features, 1).name

      assert {:ok, %{text: "Reworded", feature: ^other}} =
               run(
                 :save_spec_scenario,
                 %{scenario: first.id, text: "Reworded", feature: other},
                 ctx
               )
    end

    test "a feature is called a feature, never a topic, and nothing an integration" do
      for action <- Ash.Resource.Info.actions(SpecTools),
          text <- [action.description | Enum.map(action.arguments, & &1.description)],
          is_binary(text) do
        refute text =~ ~r/\btopics?\b|integration/i, text
      end

      for tool <- AshAi.Info.tools(Alternera.Mcp), tool.resource == SpecTools do
        refute tool.description =~ ~r/\btopics?\b|integration/i, tool.description
      end
    end
  end

  describe "who may do what" do
    test "a developer writes as a tenant admin does", ctx do
      writer = TestHelpers.member_with_key(ctx.tenant, :developer)
      writing = %{ctx | actor: writer}
      spec = spec!(writing)
      [first | _] = scenarios(spec)
      pipeline!(ctx.tenant, "quotations")

      assert {:ok, _} = run(:save_spec_scenario, %{scenario: first.id, text: "Changed"}, writing)

      assert {:ok, _} =
               run(:ask_about_spec_scenario, %{scenario: first.id, question: "Why?"}, writing)

      assert {:ok, _} =
               run(:link_spec, %{spec: spec.id, kind: :pipeline, target: "quotations"}, writing)

      assert {:ok, %{unlinked: true}} =
               run(:unlink_spec, %{spec: spec.id, kind: :pipeline, target: "quotations"}, writing)

      assert {:ok, %{removed: true}} = run(:remove_spec_scenario, %{scenario: first.id}, writing)
    end

    test "a log viewer reads and cannot write", ctx do
      spec = spec!(ctx)
      [first | _] = scenarios(spec)
      reader = TestHelpers.member_with_key(ctx.tenant, :log_viewer)

      assert {:ok, %{count: 1}} = run(:list_specs, %{}, ctx, reader)
      assert {:ok, %{brief: _}} = run(:get_spec, %{spec: spec.id}, ctx, reader)

      assert {:ok, %{features: _}} =
               run(:get_spec, %{spec: spec.name, format: "json"}, ctx, reader)

      for {action, args} <- [
            save_spec: %{name: "X"},
            save_spec_scenario: %{scenario: first.id, text: "Y"},
            undo_spec_change: %{spec: spec.id, entry: "x"},
            remove_spec_scenario: %{scenario: first.id},
            ask_about_spec_scenario: %{scenario: first.id, question: "Why?"},
            link_spec: %{spec: spec.id, kind: :pipeline, target: "x"},
            unlink_spec: %{spec: spec.id, kind: :pipeline, target: "x"},
            link_scenario_test: %{scenario: first.id, test: "x"},
            unlink_scenario_test: %{scenario: first.id, test: "x"}
          ] do
        assert {:error, %Ash.Error.Forbidden{}} = run(action, args, ctx, reader)
      end
    end

    test "a key caps its user: an admin's log viewer key reads only, and a log viewer's admin key too",
         ctx do
      spec = spec!(ctx)
      capped = TestHelpers.member_with_key(ctx.tenant, :tenant_admin, :log_viewer)
      raised = TestHelpers.member_with_key(ctx.tenant, :log_viewer, :tenant_admin)

      assert {:ok, %{count: 1}} = run(:list_specs, %{}, ctx, capped)
      assert {:error, %Ash.Error.Forbidden{}} = run(:save_spec, %{name: "X"}, ctx, capped)

      assert {:error, _} = run(:save_spec, %{name: "X"}, ctx, raised)

      assert {:error, _} =
               run(
                 :save_spec_scenario,
                 %{spec: spec.id, feature: "Accepting", text: "Y"},
                 ctx,
                 raised
               )

      assert {:ok, %{count: 1}} = run(:list_specs, %{}, ctx, raised)
    end
  end
end
