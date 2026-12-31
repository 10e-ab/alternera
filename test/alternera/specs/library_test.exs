defmodule Alternera.Specs.LibraryTest do
  @moduledoc """
  Specs against the database: a spec with its features and scenarios in
  order, what it links to, the proof a scenario's linked tests give it,
  the whole-document write, the brief for the assistant, who may do what,
  the tenant boundary and how many queries a large spec takes.
  """

  use Alternera.DataCase, async: true

  import Alternera.SpecsFixtures

  require Ash.Query

  alias Alternera.Accounts.TenantDeletion
  alias Alternera.Landscape.FlowPath
  alias Alternera.Landscape.Systems
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Specs.Library
  alias Alternera.Specs.Link
  alias Alternera.Specs.Scenario
  alias Alternera.Specs.ScenarioTest
  alias Alternera.Specs.Spec
  alias Alternera.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    %{tenant: tenant, admin: member(tenant, "tenant_admin")}
  end

  defp spec!(ctx, attrs \\ %{}) do
    {:ok, spec} =
      Library.create(
        ctx.tenant.id,
        ctx.admin,
        Map.merge(
          %{
            name: "Sales quotations",
            summary: "An accepted quotation becomes a sales order.",
            features: ["Accepting", "Changing"]
          },
          attrs
        )
      )

    spec
  end

  defp scenario!(ctx, spec, feature, text, attrs \\ %{}) do
    {:ok, scenario} =
      Library.add_scenario(
        ctx.tenant.id,
        ctx.admin,
        spec.id,
        Map.merge(%{feature: feature, text: text}, attrs)
      )

    scenario
  end

  defp view!(ctx, spec) do
    {:ok, %{} = view} = Library.get(ctx.tenant.id, ctx.admin, spec.id)
    view
  end

  defp texts(view, feature) do
    view.features
    |> Enum.find(&(&1.name == feature))
    |> Map.fetch!(:scenarios)
    |> Enum.map(& &1.scenario.text)
  end

  defp proof(view, text) do
    view.features
    |> Enum.flat_map(& &1.scenarios)
    |> Enum.find(&(&1.scenario.text == text))
    |> Map.fetch!(:proof)
  end

  defp versions(resource, id, tenant) do
    Module.concat(resource, Version)
    |> Ash.Query.filter(version_source_id == ^id)
    |> Ash.Query.sort(version_inserted_at: :asc, id: :asc)
    |> Ash.read!(authorize?: false, tenant: tenant.id)
  end

  describe "a spec" do
    test "is created with its features in order and starts at version 0", ctx do
      spec = spec!(ctx)

      assert spec.name == "Sales quotations"
      assert spec.features == ["Accepting", "Changing"]
      assert spec.version == 0

      view = view!(ctx, spec)
      assert Enum.map(view.features, & &1.name) == ["Accepting", "Changing"]
      assert Enum.all?(view.features, &(&1.scenarios == []))

      assert view.counts == %{
               proven: 0,
               failing: 0,
               cannot_run: 0,
               not_run: 0,
               no_test: 0,
               question: 0
             }
    end

    test "has a name of its own in the tenant, whatever its case", ctx do
      spec!(ctx)

      assert {:error, %Ash.Error.Invalid{} = error} =
               Library.create(ctx.tenant.id, ctx.admin, %{name: "sales QUOTATIONS"})

      assert Library.error_message(error) =~ "another spec of the tenant has this name"

      other = TestHelpers.create_tenant()
      admin = member(other, "tenant_admin")
      assert {:ok, _spec} = Library.create(other.id, admin, %{name: "Sales quotations"})
    end

    test "is renamed, a change of case included, and keeps its versions with who", ctx do
      spec = spec!(ctx)

      assert {:ok, renamed} =
               Library.update(ctx.tenant.id, ctx.admin, spec.id, %{name: "Sales Quotations"})

      assert renamed.name == "Sales Quotations"

      versions = versions(Spec, spec.id, ctx.tenant)
      assert Enum.map(versions, & &1.version_action_name) == [:create, :update]
      assert Enum.all?(versions, &(&1.user_id == ctx.admin.id))
      assert List.first(versions).changes["name"] == "Sales quotations"
    end

    test "a version names the API key that made the change", ctx do
      key = %{name: "Assistant", role: :tenant_admin}
      assistant = %{ctx.admin | __metadata__: Map.put(ctx.admin.__metadata__, :api_key, key)}

      {:ok, spec} = Library.create(ctx.tenant.id, assistant, %{name: "Invoices"})

      assert [%{api_key_name: "Assistant", user_id: user_id}] =
               versions(Spec, spec.id, ctx.tenant)

      assert user_id == ctx.admin.id
    end

    test "is deleted with its scenarios and links; what it pointed at stays", ctx do
      spec = spec!(ctx)
      pipeline = pipeline!(ctx.tenant, "quotations-to-erp")
      scenario = scenario!(ctx, spec, "Accepting", "A quotation is accepted")
      {:ok, _} = Library.link(ctx.tenant.id, ctx.admin, spec.id, :pipeline, pipeline.id)

      assert :ok = Library.delete(ctx.tenant.id, ctx.admin, spec.id)
      assert {:ok, nil} = Library.get(ctx.tenant.id, ctx.admin, spec.id)
      assert {:ok, []} = Library.list(ctx.tenant.id, ctx.admin)

      opts = [authorize?: false, tenant: ctx.tenant.id]
      assert Ash.read!(Scenario, opts) == []
      assert Ash.read!(Link, opts) == []
      assert {:ok, _} = Ash.get(Alternera.Pipelines.Pipeline, pipeline.id, opts)

      # The wording outlives the scenario.
      assert [%{changes: %{"text" => "A quotation is accepted"}} | _] =
               versions(Scenario, scenario.id, ctx.tenant)
    end
  end

  test "a spec's versions go with its tenant", ctx do
    spec = spec!(ctx)
    scenario = scenario!(ctx, spec, "Accepting", "A quotation is accepted")
    pipeline = pipeline!(ctx.tenant, "quotations-to-erp")
    {:ok, link} = Library.link(ctx.tenant.id, ctx.admin, spec.id, :pipeline, pipeline.id)

    assert {:ok, purged} = TenantDeletion.purge_unlinked_rows(ctx.tenant.id)

    assert purged["specs_versions"] == 1
    assert purged["spec_scenarios_versions"] == 1
    assert purged["spec_links_versions"] == 1
    assert versions(Spec, spec.id, ctx.tenant) == []
    assert versions(Scenario, scenario.id, ctx.tenant) == []
    assert versions(Link, link.id, ctx.tenant) == []
  end

  describe "features" do
    test "are added last or at a place, and put in another order", ctx do
      spec = spec!(ctx)

      assert {:ok, spec} = Library.add_feature(ctx.tenant.id, ctx.admin, spec.id, " Cancelling ")
      assert spec.features == ["Accepting", "Changing", "Cancelling"]

      assert {:ok, spec} = Library.add_feature(ctx.tenant.id, ctx.admin, spec.id, "Pricing", 0)
      assert spec.features == ["Pricing", "Accepting", "Changing", "Cancelling"]

      order = ["Accepting", "Pricing", "Cancelling", "Changing"]
      assert {:ok, spec} = Library.reorder_features(ctx.tenant.id, ctx.admin, spec.id, order)
      assert spec.features == order

      assert {:error, message} =
               Library.reorder_features(ctx.tenant.id, ctx.admin, spec.id, ["Accepting"])

      assert message =~ "each of the spec's features once"
    end

    test "are unique in the spec whatever their case, and never blank", ctx do
      spec = spec!(ctx)

      assert {:error, %Ash.Error.Invalid{} = twice} =
               Library.add_feature(ctx.tenant.id, ctx.admin, spec.id, "accepting")

      assert Library.error_message(twice) =~ "a feature is there twice"

      assert {:error, %Ash.Error.Invalid{} = blank} =
               Library.add_feature(ctx.tenant.id, ctx.admin, spec.id, "   ")

      assert Library.error_message(blank) =~ "a feature needs a name"
    end

    test "a rename takes the scenarios along", ctx do
      spec = spec!(ctx)
      scenario!(ctx, spec, "Accepting", "A quotation is accepted")
      scenario!(ctx, spec, "Changing", "A quotation is changed")

      assert {:ok, spec} =
               Library.rename_feature(ctx.tenant.id, ctx.admin, spec.id, "Accepting", "Accepted")

      assert spec.features == ["Accepted", "Changing"]
      view = view!(ctx, spec)
      assert texts(view, "Accepted") == ["A quotation is accepted"]
      assert texts(view, "Changing") == ["A quotation is changed"]

      assert {:error, message} =
               Library.rename_feature(ctx.tenant.id, ctx.admin, spec.id, "Gone", "Here")

      assert message =~ ~s(no feature "Gone")
    end

    test "a rename to a feature that is there changes nothing", ctx do
      spec = spec!(ctx)
      scenario!(ctx, spec, "Accepting", "A quotation is accepted")

      assert {:error, %Ash.Error.Invalid{}} =
               Library.rename_feature(ctx.tenant.id, ctx.admin, spec.id, "Accepting", "Changing")

      assert texts(view!(ctx, spec), "Accepting") == ["A quotation is accepted"]
    end

    test "an empty one is removed; one with scenarios is refused", ctx do
      spec = spec!(ctx)
      scenario!(ctx, spec, "Accepting", "A quotation is accepted")

      assert {:error, message} =
               Library.remove_feature(ctx.tenant.id, ctx.admin, spec.id, "Accepting")

      assert message == "The feature has 1 scenario: move or remove them first."

      assert {:ok, spec} = Library.remove_feature(ctx.tenant.id, ctx.admin, spec.id, "Changing")
      assert spec.features == ["Accepting"]
    end
  end

  describe "scenarios" do
    test "sit under a feature of the spec, in the order they are added or placed", ctx do
      spec = spec!(ctx)
      scenario!(ctx, spec, "Accepting", "First")
      scenario!(ctx, spec, "Accepting", "Third")
      scenario!(ctx, spec, "Accepting", "Second", %{position: 1})
      scenario!(ctx, spec, "Changing", "Other")

      view = view!(ctx, spec)
      assert texts(view, "Accepting") == ["First", "Second", "Third"]
      assert texts(view, "Changing") == ["Other"]

      assert {:error, %Ash.Error.Invalid{} = error} =
               Library.add_scenario(ctx.tenant.id, ctx.admin, spec.id, %{
                 feature: "Elsewhere",
                 text: "Nowhere to go"
               })

      assert Library.error_message(error) =~ "is not one of the spec's features"
      assert texts(view!(ctx, spec), "Accepting") == ["First", "Second", "Third"]
    end

    test "need a sentence; the parts behind it are optional and tidied", ctx do
      spec = spec!(ctx)

      assert {:error, %Ash.Error.Invalid{}} =
               Library.add_scenario(ctx.tenant.id, ctx.admin, spec.id, %{
                 feature: "Accepting",
                 text: "  "
               })

      plain = scenario!(ctx, spec, "Accepting", "A quotation is accepted")
      assert {plain.given, plain.when, plain.then, plain.question} == {[], nil, [], nil}
      assert plain.added_in_version == nil

      # String keys, as an MCP tool gives them.
      {:ok, full} =
        Library.add_scenario(ctx.tenant.id, ctx.admin, spec.id, %{
          "feature" => "Accepting",
          "text" => "An accepted quotation becomes a sales order",
          "given" => [" the customer exists ", "", "the quotation is accepted"],
          "when" => " the CRM sends it ",
          "then" => ["a sales order exists"]
        })

      assert full.given == ["the customer exists", "the quotation is accepted"]
      assert full.when == "the CRM sends it"
      assert full.then == ["a sales order exists"]
    end

    test "an edit changes only what it names and keeps the old wording as a version", ctx do
      spec = spec!(ctx)
      scenario = scenario!(ctx, spec, "Accepting", "A quote is accepted", %{given: ["a quote"]})

      assert {:ok, edited} =
               Library.update_scenario(ctx.tenant.id, ctx.admin, scenario.id, %{
                 text: "A quotation is accepted"
               })

      assert edited.text == "A quotation is accepted"
      assert edited.given == ["a quote"]

      versions = versions(Scenario, scenario.id, ctx.tenant)
      assert Enum.map(versions, & &1.version_action_name) == [:add, :edit]
      assert Enum.map(versions, & &1.changes["text"]) == [scenario.text, edited.text]
      assert Enum.all?(versions, &(&1.user_id == ctx.admin.id))

      # Saying the same again writes nothing.
      assert {:ok, _} =
               Library.update_scenario(ctx.tenant.id, ctx.admin, scenario.id, %{
                 text: "A quotation is accepted"
               })

      assert length(versions(Scenario, scenario.id, ctx.tenant)) == 2
    end

    test "move within a feature and to another one", ctx do
      spec = spec!(ctx)
      [a, _b, c] = for text <- ["A", "B", "C"], do: scenario!(ctx, spec, "Accepting", text)
      scenario!(ctx, spec, "Changing", "X")

      assert {:ok, _} = Library.move_scenario(ctx.tenant.id, ctx.admin, c.id, nil, 0)
      assert texts(view!(ctx, spec), "Accepting") == ["C", "A", "B"]

      assert {:ok, moved} = Library.move_scenario(ctx.tenant.id, ctx.admin, a.id, "Changing", 0)
      assert moved.feature == "Changing"
      view = view!(ctx, spec)
      assert texts(view, "Accepting") == ["C", "B"]
      assert texts(view, "Changing") == ["A", "X"]

      assert {:ok, _} = Library.move_scenario(ctx.tenant.id, ctx.admin, a.id, "Changing")
      assert texts(view!(ctx, spec), "Changing") == ["X", "A"]

      assert {:error, %Ash.Error.Invalid{}} =
               Library.move_scenario(ctx.tenant.id, ctx.admin, a.id, "Elsewhere", 0)
    end

    test "are removed, the others keeping their order", ctx do
      spec = spec!(ctx)
      [_a, b, _c] = for text <- ["A", "B", "C"], do: scenario!(ctx, spec, "Accepting", text)

      assert :ok = Library.remove_scenario(ctx.tenant.id, ctx.admin, b.id)
      assert texts(view!(ctx, spec), "Accepting") == ["A", "C"]
      assert {:error, :not_found} = Library.remove_scenario(ctx.tenant.id, ctx.admin, b.id)
    end

    test "a question is set and cleared", ctx do
      spec = spec!(ctx)
      scenario = scenario!(ctx, spec, "Accepting", "A quotation is accepted")

      assert {:ok, asked} =
               Library.set_question(ctx.tenant.id, ctx.admin, scenario.id, "Which price list?")

      assert asked.question == "Which price list?"
      assert proof(view!(ctx, spec), scenario.text) == :question

      assert {:ok, answered} = Library.clear_question(ctx.tenant.id, ctx.admin, scenario.id)
      assert answered.question == nil
      assert proof(view!(ctx, spec), scenario.text) == :no_test
    end
  end

  describe "links" do
    setup ctx do
      {:ok, crm} = Systems.create(ctx.tenant.id, ctx.admin, %{key: "crm", name: "CRM"})
      {:ok, erp} = Systems.create(ctx.tenant.id, ctx.admin, %{key: "erp", name: "ERP"})
      %{crm: crm, erp: erp, pipeline: pipeline!(ctx.tenant, "quotations-to-erp")}
    end

    test "a spec points at systems with their roles, pipelines and API definitions", ctx do
      spec = spec!(ctx)
      tenant = ctx.tenant.id

      {:ok, api} =
        ApiDefinition.create(
          %{
            tenant_id: tenant,
            name: "Quotations API",
            namespace: "quotations",
            document: %{
              "openapi" => "3.1.0",
              "info" => %{"title" => "Quotations", "version" => "1"},
              "paths" => %{}
            }
          },
          actor: ctx.admin,
          tenant: tenant
        )

      {:ok, _} = Library.link(tenant, ctx.admin, spec.id, :system, ctx.crm.id, role: "sends")
      {:ok, _} = Library.link(tenant, ctx.admin, spec.id, "system", ctx.erp.id, role: "receives")
      {:ok, _} = Library.link(tenant, ctx.admin, spec.id, :pipeline, ctx.pipeline.id)
      {:ok, _} = Library.link(tenant, ctx.admin, spec.id, :api_definition, api.id)

      view = view!(ctx, spec)

      assert Enum.map(view.participants, &{&1.name, &1.role}) ==
               [{"CRM", "sends"}, {"ERP", "receives"}]

      assert [%{name: "quotations-to-erp", id: id, exists?: true, role: nil}] = view.pipelines
      assert id == ctx.pipeline.id
      assert [%{name: "Quotations API", exists?: true}] = view.api_definitions

      assert {:ok, [listed]} = Library.list(tenant, ctx.admin)
      assert listed.spec.id == spec.id
      assert Enum.map(listed.participants, & &1.name) == ["CRM", "ERP"]
      assert Enum.map(listed.pipelines, & &1.name) == ["quotations-to-erp"]
      assert Enum.map(listed.api_definitions, & &1.name) == ["Quotations API"]
    end

    test "linking again gives the same link and changes the role only when one is given", ctx do
      spec = spec!(ctx)
      tenant = ctx.tenant.id

      {:ok, link} = Library.link(tenant, ctx.admin, spec.id, :system, ctx.crm.id, role: "sends")
      {:ok, again} = Library.link(tenant, ctx.admin, spec.id, :system, ctx.crm.id)
      assert again.id == link.id
      assert again.role == "sends"

      {:ok, changed} =
        Library.link(tenant, ctx.admin, spec.id, :system, ctx.crm.id, role: "looked_up")

      assert changed.id == link.id
      assert changed.role == "looked_up"

      assert Enum.map(versions(Link, link.id, ctx.tenant), & &1.version_action_name) ==
               [:create, :set_role]
    end

    test "only a system has a role, and only the three kinds are linked", ctx do
      spec = spec!(ctx)
      tenant = ctx.tenant.id

      assert {:error, %Ash.Error.Invalid{} = error} =
               Library.link(tenant, ctx.admin, spec.id, :pipeline, ctx.pipeline.id, role: "runs")

      assert Library.error_message(error) =~ "only a system has a role"

      # A system's role is one of the six a request's systems have.
      assert {:error, error} =
               Library.link(tenant, ctx.admin, spec.id, :system, ctx.crm.id, role: "asks")

      assert Library.error_message(error) =~
               "asks is not one of sends, receives, sends_receives, looked_up, between, other"

      assert {:error, message} = Library.link(tenant, ctx.admin, spec.id, "client", ctx.crm.id)
      assert message =~ "a system, a pipeline or an api_definition"
    end

    test "a link to something the tenant does not have is refused", ctx do
      spec = spec!(ctx)

      assert {:error, %Ash.Error.Invalid{} = error} =
               Library.link(ctx.tenant.id, ctx.admin, spec.id, :system, Ecto.UUID.generate())

      assert Library.error_message(error) =~ "is not a system of the tenant"
    end

    test "a target that is deleted keeps its name and is marked gone", ctx do
      spec = spec!(ctx)
      tenant = ctx.tenant.id
      {:ok, _} = Library.link(tenant, ctx.admin, spec.id, :system, ctx.crm.id, role: "sends")
      {:ok, _} = Library.link(tenant, ctx.admin, spec.id, :pipeline, ctx.pipeline.id)

      {:ok, _} = Systems.update(ctx.erp, ctx.admin, %{name: "ERP"})
      :ok = Systems.delete(ctx.crm, ctx.admin)
      :ok = Ash.destroy(ctx.pipeline, authorize?: false, tenant: tenant)

      view = view!(ctx, spec)
      assert [%{name: "CRM", role: "sends", exists?: false}] = view.participants
      assert [%{name: "quotations-to-erp", exists?: false}] = view.pipelines
      assert {:ok, [%{participants: [%{exists?: false}]}]} = Library.list(tenant, ctx.admin)
      assert Library.brief(view) =~ "Participants: CRM (sends, removed)"

      assert :ok = Library.unlink(tenant, ctx.admin, spec.id, :system, ctx.crm.id)
      assert view!(ctx, spec).participants == []
    end

    test "a link shows the target's name of today", ctx do
      spec = spec!(ctx)
      {:ok, _} = Library.link(ctx.tenant.id, ctx.admin, spec.id, :system, ctx.crm.id)
      {:ok, _} = Systems.update(ctx.crm, ctx.admin, %{name: "Customer system"})

      assert [%{name: "Customer system", exists?: true}] = view!(ctx, spec).participants
    end

    test "unlinking what is not linked is not found", ctx do
      spec = spec!(ctx)

      assert {:error, :not_found} =
               Library.unlink(ctx.tenant.id, ctx.admin, spec.id, :system, ctx.crm.id)
    end

    test "for_pipeline gives the specs a pipeline serves", ctx do
      tenant = ctx.tenant.id
      quotations = spec!(ctx)
      orders = spec!(ctx, %{name: "Orders"})
      _unrelated = spec!(ctx, %{name: "Invoices"})
      other = pipeline!(ctx.tenant, "other")

      {:ok, _} = Library.link(tenant, ctx.admin, quotations.id, :pipeline, ctx.pipeline.id)
      {:ok, _} = Library.link(tenant, ctx.admin, orders.id, :pipeline, ctx.pipeline.id)
      {:ok, _} = Library.link(tenant, ctx.admin, orders.id, :pipeline, other.id)

      assert {:ok, specs} = Library.for_pipeline(tenant, ctx.admin, ctx.pipeline.id)
      assert Enum.map(specs, & &1.name) == ["Orders", "Sales quotations"]

      assert {:ok, [%{name: "Orders"}]} = Library.for_pipeline(tenant, ctx.admin, other.id)
      assert {:ok, []} = Library.for_pipeline(tenant, ctx.admin, Ecto.UUID.generate())
      assert {:ok, []} = Library.for_pipeline(tenant, ctx.admin, "not an id")
    end
  end

  describe "proof" do
    setup ctx do
      spec = spec!(ctx)
      pipeline = pipeline!(ctx.tenant, "quotations-to-erp")
      {:ok, _} = Library.link(ctx.tenant.id, ctx.admin, spec.id, :pipeline, pipeline.id)
      scenario = scenario!(ctx, spec, "Accepting", "A quotation is accepted")
      %{spec: spec, pipeline: pipeline, scenario: scenario}
    end

    defp link_test!(ctx, test),
      do: {:ok, _} = Library.link_test(ctx.tenant.id, ctx.admin, ctx.scenario.id, test.id)

    test "follows the latest result of each linked test", ctx do
      text = ctx.scenario.text
      assert proof(view!(ctx, ctx.spec), text) == :no_test

      first = pipeline_test!(ctx.pipeline, "accepts a quotation")
      second = pipeline_test!(ctx.pipeline, "answers with the order number")
      link_test!(ctx, first)
      link_test!(ctx, second)
      assert proof(view!(ctx, ctx.spec), text) == :not_run

      result!(first, :passed)
      assert proof(view!(ctx, ctx.spec), text) == :not_run

      result!(second, :failed)
      assert proof(view!(ctx, ctx.spec), text) == :failing

      result!(second, :passed)
      view = view!(ctx, ctx.spec)
      assert proof(view, text) == :proven
      assert view.counts.proven == 1

      [%{tests: tests}] = Enum.flat_map(view.features, & &1.scenarios)

      assert Enum.map(tests, &{&1.name, &1.pipeline, &1.outcome, &1.enabled}) == [
               {"accepts a quotation", "quotations-to-erp", :passed, true},
               {"answers with the order number", "quotations-to-erp", :passed, true}
             ]

      assert Enum.all?(tests, &match?(%DateTime{}, &1.ran_at))
      assert Enum.map(tests, & &1.id) == [first.id, second.id]

      assert {:ok, [%{counts: %{proven: 1, no_test: 0}}]} =
               Library.list(ctx.tenant.id, ctx.admin)
    end

    test "a disabled test proves nothing and is still listed", ctx do
      test = pipeline_test!(ctx.pipeline, "accepts a quotation", %{enabled: false})
      link_test!(ctx, test)
      result!(test, :passed)

      view = view!(ctx, ctx.spec)
      assert proof(view, ctx.scenario.text) == :no_test
      assert [%{tests: [%{enabled: false, outcome: :passed}]}] = hd(view.features).scenarios

      failing = pipeline_test!(ctx.pipeline, "refuses an expired one", %{enabled: false})
      enabled = pipeline_test!(ctx.pipeline, "answers with the order number")
      link_test!(ctx, failing)
      link_test!(ctx, enabled)
      result!(failing, :failed)
      result!(enabled, :passed)

      assert proof(view!(ctx, ctx.spec), ctx.scenario.text) == :proven
    end

    test "a deleted test takes its link along", ctx do
      test = pipeline_test!(ctx.pipeline, "accepts a quotation")
      link_test!(ctx, test)
      result!(test, :passed)
      assert proof(view!(ctx, ctx.spec), ctx.scenario.text) == :proven

      :ok = Ash.destroy(test, authorize?: false, tenant: ctx.tenant.id)

      view = view!(ctx, ctx.spec)
      assert proof(view, ctx.scenario.text) == :no_test
      assert [%{tests: []}] = hd(view.features).scenarios
      assert Ash.read!(ScenarioTest, authorize?: false, tenant: ctx.tenant.id) == []
    end

    test "a question wins over passing tests", ctx do
      test = pipeline_test!(ctx.pipeline, "accepts a quotation")
      link_test!(ctx, test)
      result!(test, :passed)

      {:ok, _} = Library.set_question(ctx.tenant.id, ctx.admin, ctx.scenario.id, "Which list?")

      view = view!(ctx, ctx.spec)
      assert proof(view, ctx.scenario.text) == :question

      assert view.counts == %{
               proven: 0,
               failing: 0,
               cannot_run: 0,
               not_run: 0,
               no_test: 0,
               question: 1
             }
    end

    test "only a test of a pipeline the spec links to is linked, once", ctx do
      tenant = ctx.tenant.id
      other = pipeline!(ctx.tenant, "elsewhere")
      stranger = pipeline_test!(other, "something else")

      assert {:error, %Ash.Error.Invalid{} = error} =
               Library.link_test(tenant, ctx.admin, ctx.scenario.id, stranger.id)

      assert Library.error_message(error) =~ "is not a test of a pipeline linked to the spec"

      assert {:error, %Ash.Error.Invalid{}} =
               Library.link_test(tenant, ctx.admin, ctx.scenario.id, Ecto.UUID.generate())

      test = pipeline_test!(ctx.pipeline, "accepts a quotation")
      {:ok, pair} = Library.link_test(tenant, ctx.admin, ctx.scenario.id, test.id)
      assert {:ok, again} = Library.link_test(tenant, ctx.admin, ctx.scenario.id, test.id)
      assert again.id == pair.id

      # The resource holds the pair unique whoever writes it.
      assert {:error, %Ash.Error.Invalid{}} =
               Ash.create(
                 ScenarioTest,
                 %{scenario_id: ctx.scenario.id, pipeline_test_id: test.id},
                 authorize?: false,
                 tenant: tenant
               )

      assert :ok = Library.unlink_test(tenant, ctx.admin, ctx.scenario.id, test.id)

      assert {:error, :not_found} =
               Library.unlink_test(tenant, ctx.admin, ctx.scenario.id, test.id)
    end

    test "unlinking a pipeline takes its tests off the scenarios, and says so first", ctx do
      tenant = ctx.tenant.id
      test = pipeline_test!(ctx.pipeline, "accepts a quotation")
      link_test!(ctx, test)
      scenario_id = ctx.scenario.id

      assert {:ok,
              %{
                scenarios: [%{scenario_id: ^scenario_id, text: text, tests: 1, left: 0}],
                flows: [],
                data: []
              }} =
               Library.unlink_effect(tenant, ctx.admin, ctx.spec.id, :pipeline, ctx.pipeline.id)

      assert text == ctx.scenario.text

      assert :ok = Library.unlink(tenant, ctx.admin, ctx.spec.id, :pipeline, ctx.pipeline.id)

      assert {:ok, view} = Library.get(tenant, ctx.admin, ctx.spec.id)
      assert view.pipelines == []

      for feature <- view.features, row <- feature.scenarios do
        assert row.tests == []
      end

      assert {:ok, %{}} =
               Ash.get(Alternera.Testing.PipelineTest, test.id,
                 tenant: tenant,
                 authorize?: false
               )
    end

    test "unlinking a system, or a pipeline that proves nothing, takes nothing", ctx do
      tenant = ctx.tenant.id

      nothing = %{scenarios: [], flows: [], data: []}

      assert {:ok, ^nothing} =
               Library.unlink_effect(tenant, ctx.admin, ctx.spec.id, :pipeline, ctx.pipeline.id)

      assert {:ok, ^nothing} =
               Library.unlink_effect(
                 tenant,
                 ctx.admin,
                 ctx.spec.id,
                 :system,
                 Ecto.UUID.generate()
               )
    end
  end

  describe "the landscape" do
    setup ctx do
      tenant = ctx.tenant.id
      {:ok, crm} = Systems.create(tenant, ctx.admin, %{key: "crm", name: "CRM"})
      {:ok, erp} = Systems.create(tenant, ctx.admin, %{key: "erp", name: "ERP"})
      {:ok, queue} = Systems.create(tenant, ctx.admin, %{key: "queue", name: "Message queue"})
      spec = spec!(ctx)
      {:ok, _} = Library.link(tenant, ctx.admin, spec.id, :system, crm.id, role: "sends")
      {:ok, _} = Library.link(tenant, ctx.admin, spec.id, :system, erp.id, role: "receives")
      {:ok, _} = Library.link(tenant, ctx.admin, spec.id, :system, queue.id, role: "between")
      pipeline = pipeline!(ctx.tenant, "quotations-to-erp")
      {:ok, _} = Library.link(tenant, ctx.admin, spec.id, :pipeline, pipeline.id)
      %{spec: spec, crm: crm, erp: erp, queue: queue, pipeline: pipeline}
    end

    test "a spec holds flows and data rows in a request's shape, each with an id", ctx do
      tenant = ctx.tenant.id

      assert {:ok, spec} =
               Library.set_flows(tenant, ctx.admin, ctx.spec.id, [
                 %{
                   name: " Create a quotation ",
                   from: ctx.crm.id,
                   to: [ctx.erp.id, ctx.erp.id, ""],
                   comes_through: ctx.queue.id,
                   pipeline_id: ctx.pipeline.id,
                   unknown: "dropped"
                 },
                 %{"name" => "Report", "from" => [ctx.erp.id], "to" => [ctx.crm.id]}
               ])

      assert [created, report] = spec.flows
      assert {:ok, _} = Ecto.UUID.cast(created["id"])
      assert created["id"] != report["id"]

      assert Map.delete(created, "id") == %{
               "name" => "Create a quotation",
               "from" => [ctx.crm.id],
               "to" => [ctx.erp.id],
               "comes_through" => ctx.queue.id,
               "pipeline_id" => ctx.pipeline.id
             }

      assert {:ok, spec} =
               Library.set_data_rows(tenant, ctx.admin, ctx.spec.id, [
                 %{what: "Quotation head", from: "CRM", to: "ERP", sensitivity: "Business"}
               ])

      assert [%{"id" => data_id, "what" => "Quotation head", "from" => "CRM", "to" => "ERP"}] =
               spec.data_rows

      # Saved again, the rows keep their ids.
      assert {:ok, again} = Library.set_flows(tenant, ctx.admin, ctx.spec.id, spec.flows)
      assert again.flows == spec.flows

      view = view!(ctx, ctx.spec)
      assert view.flows == spec.flows
      assert [%{"id" => ^data_id}] = view.data_rows

      crm = %{id: ctx.crm.id, name: "CRM", role: "sends", exists?: true}
      erp = %{id: ctx.erp.id, name: "ERP", role: "receives", exists?: true}
      queue = %{id: ctx.queue.id, name: "Message queue", role: "between", exists?: true}
      assert view.systems == [crm, erp, queue]

      # The shape the request's picture reads.
      assert FlowPath.path_words(created, view.systems, "spec") ==
               "CRM → Message queue → Alternera → ERP"

      assert FlowPath.named?(created)
      refute FlowPath.named?(report)
    end

    test "a flow is added, replaced by its id, moved and removed", ctx do
      tenant = ctx.tenant.id

      assert {:ok, %{"id" => first} = saved} =
               Library.put_flow(tenant, ctx.admin, ctx.spec.id, %{name: "Create"})

      assert saved == %{"id" => first, "name" => "Create"}

      assert {:ok, %{"id" => second}} =
               Library.put_flow(tenant, ctx.admin, ctx.spec.id, %{"name" => "Update"}, 0)

      assert Enum.map(view!(ctx, ctx.spec).flows, & &1["name"]) == ["Update", "Create"]

      # The whole row is replaced, in its place.
      assert {:ok, %{"id" => ^first, "name" => "Create a quotation", "does" => "Creates it"}} =
               Library.put_flow(tenant, ctx.admin, ctx.spec.id, %{
                 "id" => first,
                 "name" => "Create a quotation",
                 "does" => "Creates it"
               })

      assert Enum.map(view!(ctx, ctx.spec).flows, & &1["id"]) == [second, first]

      assert {:ok, _} =
               Library.put_flow(
                 tenant,
                 ctx.admin,
                 ctx.spec.id,
                 %{"id" => first, "name" => "C"},
                 0
               )

      assert Enum.map(view!(ctx, ctx.spec).flows, & &1["id"]) == [first, second]

      assert {:ok, spec} = Library.remove_flow(tenant, ctx.admin, ctx.spec.id, second)
      assert [%{"id" => ^first}] = spec.flows

      assert {:error, "The spec has no such flow."} =
               Library.remove_flow(tenant, ctx.admin, ctx.spec.id, second)

      assert {:error, "A flow needs a name."} =
               Library.put_flow(tenant, ctx.admin, ctx.spec.id, %{"does" => "Nothing"})

      assert [%{"id" => ^first}] = view!(ctx, ctx.spec).flows
    end

    test "a data row is added, replaced by its id and removed", ctx do
      tenant = ctx.tenant.id

      assert {:ok, %{"id" => id}} =
               Library.put_data_row(tenant, ctx.admin, ctx.spec.id, %{what: "Lines", from: "CRM"})

      assert {:ok, %{"id" => ^id, "what" => "Lines and charges"} = saved} =
               Library.put_data_row(tenant, ctx.admin, ctx.spec.id, %{
                 "id" => id,
                 "what" => "Lines and charges"
               })

      refute Map.has_key?(saved, "from")
      assert {:ok, %{data_rows: []}} = Library.remove_data_row(tenant, ctx.admin, ctx.spec.id, id)

      assert {:error, "The spec has no such data row."} =
               Library.remove_data_row(tenant, ctx.admin, ctx.spec.id, id)

      assert {:error, "A data row needs what moves."} =
               Library.put_data_row(tenant, ctx.admin, ctx.spec.id, %{"from" => "CRM"})
    end

    test "a flow names only systems the spec links to and a pipeline of the tenant", ctx do
      tenant = ctx.tenant.id
      {:ok, other} = Systems.create(tenant, ctx.admin, %{key: "wms", name: "WMS"})

      for key <- ~w(from to comes_through goes_through) do
        assert {:error, error} =
                 Library.put_flow(tenant, ctx.admin, ctx.spec.id, %{
                   "name" => "Ship",
                   key => other.id
                 })

        message = Library.error_message(error)
        assert message =~ "flows name a system that is not linked to the spec (Ship "
        assert message =~ "link the system first"
      end

      elsewhere = TestHelpers.create_tenant()
      foreign = pipeline!(elsewhere, "not ours")

      assert {:error, error} =
               Library.put_flow(tenant, ctx.admin, ctx.spec.id, %{
                 "name" => "Ship",
                 "pipeline_id" => foreign.id
               })

      assert Library.error_message(error) =~
               "flows name a pipeline that is not a pipeline of this tenant (#{foreign.id})"

      assert view!(ctx, ctx.spec).flows == []
    end

    test "unlinking a system says which flows and data rows go, and takes them along", ctx do
      tenant = ctx.tenant.id

      {:ok, %{"id" => create}} =
        Library.put_flow(tenant, ctx.admin, ctx.spec.id, %{
          name: "Create",
          from: [ctx.crm.id],
          to: [ctx.erp.id]
        })

      {:ok, %{"id" => report}} =
        Library.put_flow(tenant, ctx.admin, ctx.spec.id, %{
          name: "Report",
          from: [ctx.erp.id],
          goes_through: ctx.queue.id,
          to: []
        })

      {:ok, %{"id" => head}} =
        Library.put_data_row(tenant, ctx.admin, ctx.spec.id, %{
          what: "Head",
          from: "crm",
          to: "ERP"
        })

      {:ok, %{"id" => stock}} =
        Library.put_data_row(tenant, ctx.admin, ctx.spec.id, %{what: "Stock", from: "ERP"})

      assert {:ok, effect} =
               Library.unlink_effect(tenant, ctx.admin, ctx.spec.id, :system, ctx.crm.id)

      assert effect == %{
               scenarios: [],
               flows: [%{id: create, name: "Create"}],
               data: [%{id: head, what: "Head"}]
             }

      assert {:ok, %{flows: [%{id: ^report}], data: []}} =
               Library.unlink_effect(tenant, ctx.admin, ctx.spec.id, :system, ctx.queue.id)

      assert :ok = Library.unlink(tenant, ctx.admin, ctx.spec.id, :system, ctx.crm.id)

      view = view!(ctx, ctx.spec)
      assert Enum.map(view.flows, & &1["id"]) == [report]
      assert Enum.map(view.data_rows, & &1["id"]) == [stock]
      assert Enum.map(view.systems, & &1.name) == ["ERP", "Message queue"]

      # What is left can still be saved.
      assert {:ok, _} = Library.set_flows(tenant, ctx.admin, ctx.spec.id, view.flows)
    end

    test "the brief lists the flows with their path and pipeline, and the data", ctx do
      tenant = ctx.tenant.id

      {:ok, _} =
        Library.set_flows(tenant, ctx.admin, ctx.spec.id, [
          %{
            name: "Create a quotation",
            from: [ctx.crm.id],
            to: [ctx.erp.id],
            pipeline_id: ctx.pipeline.id
          },
          %{name: "Report", from: [ctx.erp.id], goes_through: ctx.queue.id, to: [ctx.crm.id]}
        ])

      {:ok, _} =
        Library.set_data_rows(tenant, ctx.admin, ctx.spec.id, [
          %{what: "Quotation head", from: "CRM", to: "ERP", sensitivity: "Business"}
        ])

      {:ok, brief} = Library.brief(tenant, ctx.admin, ctx.spec.id)

      assert brief =~ """
             ## Landscape

             - Flow Create a quotation: CRM → Alternera → ERP (pipeline quotations-to-erp)
             - Flow Report: ERP → Alternera → Message queue → CRM (planned)
             - Data Quotation head: CRM → ERP (Business)
             """

      refute brief =~ ctx.crm.id
    end

    test "a member who may not write is refused, another tenant finds nothing", ctx do
      viewer = member(ctx.tenant, "log_viewer")

      assert {:error, %Ash.Error.Forbidden{}} =
               Library.put_flow(ctx.tenant.id, viewer, ctx.spec.id, %{name: "Create"})

      other = TestHelpers.create_tenant()
      admin = member(other, "tenant_admin")

      assert {:error, :not_found} = Library.put_flow(other.id, admin, ctx.spec.id, %{name: "C"})
      assert {:error, :not_found} = Library.set_data_rows(other.id, admin, ctx.spec.id, [])
    end
  end

  describe "the whole-document write" do
    @document %{
      "name" => "Sales quotations",
      "summary" => "An accepted quotation becomes a sales order.",
      "features" => [
        %{
          "name" => "Accepting",
          "scenarios" => [
            %{
              "text" => "An accepted quotation becomes a sales order",
              "given" => ["the customer exists"],
              "when" => "the CRM sends the quotation",
              "then" => ["a sales order exists", "the CRM gets the order number"]
            },
            %{"text" => "A quotation for an unknown customer is refused"}
          ]
        },
        %{"name" => "Changing", "scenarios" => []},
        "Cancelling"
      ]
    }

    test "creates a spec with its features and scenarios in order", ctx do
      assert {:ok, view} = Library.write_document(ctx.tenant.id, ctx.admin, @document)

      assert view.spec.name == "Sales quotations"
      assert Enum.map(view.features, & &1.name) == ["Accepting", "Changing", "Cancelling"]

      assert texts(view, "Accepting") == [
               "An accepted quotation becomes a sales order",
               "A quotation for an unknown customer is refused"
             ]

      [%{scenario: first} | _] = hd(view.features).scenarios
      assert first.given == ["the customer exists"]
      assert first.when == "the CRM sends the quotation"
      assert first.then == ["a sales order exists", "the CRM gets the order number"]
    end

    test "writes nothing when a part of it is refused", ctx do
      document =
        Map.put(@document, "features", [
          %{"name" => "Accepting", "scenarios" => [%{"text" => "Fine"}, %{"text" => " "}]}
        ])

      assert {:error, %Ash.Error.Invalid{}} =
               Library.write_document(ctx.tenant.id, ctx.admin, document)

      assert {:ok, []} = Library.list(ctx.tenant.id, ctx.admin)

      assert {:error, "Each feature of the document needs a name."} =
               Library.write_document(ctx.tenant.id, ctx.admin, %{name: "X", features: [%{}]})

      assert {:error, "A scenario is a map with its text."} =
               Library.write_document(ctx.tenant.id, ctx.admin, %{
                 name: "X",
                 features: [%{name: "A", scenarios: ["a sentence"]}]
               })
    end

    test "updates by id: wording, feature and place, leaving out what it does not carry", ctx do
      {:ok, view} = Library.write_document(ctx.tenant.id, ctx.admin, @document)
      [first, second] = Enum.map(hd(view.features).scenarios, & &1.scenario)

      document = %{
        id: view.spec.id,
        summary: "Accepted quotations become sales orders.",
        features: [
          %{name: "Refusing", scenarios: [%{id: second.id, question: "Who is told?"}]},
          %{
            name: "Accepting",
            scenarios: [
              %{text: "A quotation is accepted twice"},
              %{id: first.id, text: "An accepted quotation becomes an order", then: []}
            ]
          }
        ]
      }

      assert {:ok, view} = Library.write_document(ctx.tenant.id, ctx.admin, document)

      assert view.spec.name == "Sales quotations"
      assert view.spec.summary == "Accepted quotations become sales orders."

      # The document's features first, then the ones it does not name.
      assert Enum.map(view.features, & &1.name) ==
               ["Refusing", "Accepting", "Changing", "Cancelling"]

      assert texts(view, "Refusing") == ["A quotation for an unknown customer is refused"]

      assert texts(view, "Accepting") ==
               ["A quotation is accepted twice", "An accepted quotation becomes an order"]

      [_new, %{scenario: edited}] = Enum.at(view.features, 1).scenarios
      assert edited.id == first.id
      assert edited.given == ["the customer exists"]
      assert edited.when == "the CRM sends the quotation"
      assert edited.then == []

      [%{scenario: asked, proof: :question}] = hd(view.features).scenarios
      assert asked.id == second.id
      assert asked.question == "Who is told?"
    end

    test "sending the same document again doubles nothing", ctx do
      {:ok, view} = Library.write_document(ctx.tenant.id, ctx.admin, @document)
      ids = for feature <- view.features, row <- feature.scenarios, do: row.scenario.id

      again = Map.put(@document, "id", view.spec.id)
      assert {:ok, same} = Library.write_document(ctx.tenant.id, ctx.admin, again)

      assert for(feature <- same.features, row <- feature.scenarios, do: row.scenario.id) == ids
      assert Enum.map(same.features, & &1.name) == Enum.map(view.features, & &1.name)
      # Nothing changed, so nothing new is in the history.
      assert length(versions(Scenario, hd(ids), ctx.tenant)) == 1
      assert length(versions(Spec, view.spec.id, ctx.tenant)) == 1
    end

    test "keeps the scenarios it does not name, after its own", ctx do
      {:ok, view} = Library.write_document(ctx.tenant.id, ctx.admin, @document)

      document = %{
        id: view.spec.id,
        features: [%{name: "Accepting", scenarios: [%{text: "A new first one"}]}]
      }

      assert {:ok, view} = Library.write_document(ctx.tenant.id, ctx.admin, document)

      assert texts(view, "Accepting") == [
               "A new first one",
               "An accepted quotation becomes a sales order",
               "A quotation for an unknown customer is refused"
             ]

      assert Enum.map(view.features, & &1.name) == ["Accepting", "Changing", "Cancelling"]
    end

    test "removes what it leaves out only when it says replace", ctx do
      {:ok, view} = Library.write_document(ctx.tenant.id, ctx.admin, @document)
      [first, second] = Enum.map(hd(view.features).scenarios, & &1.scenario)

      document = %{
        id: view.spec.id,
        replace: true,
        features: [%{name: "Accepting", scenarios: [%{id: second.id}]}]
      }

      assert {:ok, view} = Library.write_document(ctx.tenant.id, ctx.admin, document)

      assert Enum.map(view.features, & &1.name) == ["Accepting"]
      assert texts(view, "Accepting") == ["A quotation for an unknown customer is refused"]

      # The removed scenario's wording is still in its versions.
      assert [:add, :destroy] ==
               Enum.map(versions(Scenario, first.id, ctx.tenant), & &1.version_action_name)
    end

    test "refuses a scenario id that is not the spec's, or one named twice", ctx do
      {:ok, view} = Library.write_document(ctx.tenant.id, ctx.admin, @document)
      [first | _] = Enum.map(hd(view.features).scenarios, & &1.scenario)
      other = spec!(ctx, %{name: "Orders"})
      foreign = scenario!(ctx, other, "Accepting", "An order is accepted")

      document = fn scenarios ->
        %{id: view.spec.id, features: [%{name: "Accepting", scenarios: scenarios}]}
      end

      assert {:error, message} =
               Library.write_document(ctx.tenant.id, ctx.admin, document.([%{id: foreign.id}]))

      assert message =~ "is not a scenario of this spec"

      assert {:error, "The document names a scenario twice."} =
               Library.write_document(
                 ctx.tenant.id,
                 ctx.admin,
                 document.([%{id: first.id}, %{id: first.id}])
               )

      assert {:error, :not_found} =
               Library.write_document(ctx.tenant.id, ctx.admin, %{id: Ecto.UUID.generate()})
    end
  end

  describe "the brief" do
    test "is the spec as short Markdown, with no ids, times or test names", ctx do
      tenant = ctx.tenant.id
      {:ok, crm} = Systems.create(tenant, ctx.admin, %{key: "crm", name: "CRM"})
      {:ok, erp} = Systems.create(tenant, ctx.admin, %{key: "erp", name: "ERP"})
      pipeline = pipeline!(ctx.tenant, "quotations-to-erp")

      {:ok, view} = Library.write_document(tenant, ctx.admin, @document)
      spec = view.spec
      {:ok, _} = Library.link(tenant, ctx.admin, spec.id, :system, crm.id, role: "sends")
      {:ok, _} = Library.link(tenant, ctx.admin, spec.id, :system, erp.id)
      {:ok, _} = Library.link(tenant, ctx.admin, spec.id, :pipeline, pipeline.id)

      [first, second] = Enum.map(hd(view.features).scenarios, & &1.scenario)
      test = pipeline_test!(pipeline, "accepts a quotation")
      {:ok, _} = Library.link_test(tenant, ctx.admin, first.id, test.id)
      result!(test, :passed)
      {:ok, _} = Library.set_question(tenant, ctx.admin, second.id, "Who is told?")

      assert {:ok, brief} = Library.brief(tenant, ctx.admin, spec.id)

      assert brief == """
             # Sales quotations

             An accepted quotation becomes a sales order.

             Participants: CRM (sends), ERP

             ## Accepting

             - An accepted quotation becomes a sales order [proven]
               Given: the customer exists
               When: the CRM sends the quotation
               Then: a sales order exists; the CRM gets the order number
             - A quotation for an unknown customer is refused [question]
               Question: Who is told?

             ## Changing

             (no scenarios yet)

             ## Cancelling

             (no scenarios yet)
             """

      refute brief =~ spec.id
      refute brief =~ "accepts a quotation"
      assert brief == Library.brief(view!(ctx, spec))
      assert {:error, :not_found} = Library.brief(tenant, ctx.admin, Ecto.UUID.generate())
    end

    test "says each proof state in one word", ctx do
      spec = spec!(ctx, %{summary: nil, features: ["Accepting"]})
      pipeline = pipeline!(ctx.tenant, "quotations-to-erp")
      {:ok, _} = Library.link(ctx.tenant.id, ctx.admin, spec.id, :pipeline, pipeline.id)

      for {text, outcome} <- [{"Fails", :failed}, {"Never ran", nil}] do
        scenario = scenario!(ctx, spec, "Accepting", text)
        test = pipeline_test!(pipeline, text)
        {:ok, _} = Library.link_test(ctx.tenant.id, ctx.admin, scenario.id, test.id)
        if outcome, do: result!(test, outcome)
      end

      scenario!(ctx, spec, "Accepting", "No test")

      assert Library.brief(view!(ctx, spec)) == """
             # Sales quotations

             ## Accepting

             - Fails [failing]
             - Never ran [not-run]
             - No test [untested]
             """
    end
  end

  describe "who may do what" do
    test "a developer writes, as for tests", ctx do
      spec = spec!(ctx)
      writer = member(ctx.tenant, "developer")
      tenant = ctx.tenant.id

      assert {:ok, _} = Library.update(tenant, writer, spec.id, %{summary: "Mine"})
      assert {:ok, _} = Library.add_feature(tenant, writer, spec.id, "Mine")

      assert {:ok, scenario} =
               Library.add_scenario(tenant, writer, spec.id, %{feature: "Mine", text: "X"})

      assert {:ok, _} = Library.set_question(tenant, writer, scenario.id, "Which one?")
      assert :ok = Library.remove_scenario(tenant, writer, scenario.id)
      assert {:ok, _} = Library.create(tenant, writer, %{name: "Orders"})
    end

    for role <- ["log_viewer"] do
      test "a #{role} reads and cannot write", ctx do
        spec = spec!(ctx)
        scenario = scenario!(ctx, spec, "Accepting", "A quotation is accepted")
        reader = member(ctx.tenant, unquote(role))
        tenant = ctx.tenant.id

        assert {:ok, [_]} = Library.list(tenant, reader)
        assert {:ok, %{features: [%{scenarios: [_]}, _]}} = Library.get(tenant, reader, spec.id)
        assert {:ok, _brief} = Library.brief(tenant, reader, spec.id)

        assert {:error, %Ash.Error.Forbidden{} = error} =
                 Library.create(tenant, reader, %{name: "Orders"})

        assert Library.error_message(error) == "You may not do this."

        assert {:error, %Ash.Error.Forbidden{}} =
                 Library.update(tenant, reader, spec.id, %{summary: "Mine"})

        assert {:error, %Ash.Error.Forbidden{}} = Library.delete(tenant, reader, spec.id)

        assert {:error, %Ash.Error.Forbidden{}} =
                 Library.add_feature(tenant, reader, spec.id, "Mine")

        assert {:error, %Ash.Error.Forbidden{}} =
                 Library.add_scenario(tenant, reader, spec.id, %{feature: "Accepting", text: "X"})

        assert {:error, %Ash.Error.Forbidden{}} =
                 Library.update_scenario(tenant, reader, scenario.id, %{text: "Mine"})

        assert {:error, %Ash.Error.Forbidden{}} =
                 Library.remove_scenario(tenant, reader, scenario.id)

        assert {:error, %Ash.Error.Forbidden{}} =
                 Library.write_document(tenant, reader, %{id: spec.id, summary: "Mine"})

        pipeline = pipeline!(ctx.tenant, "quotations-to-erp")

        assert {:error, %Ash.Error.Forbidden{}} =
                 Library.link(tenant, reader, spec.id, :pipeline, pipeline.id)

        {:ok, _} = Library.link(tenant, ctx.admin, spec.id, :pipeline, pipeline.id)
        test = pipeline_test!(pipeline, "accepts a quotation")

        assert {:error, %Ash.Error.Forbidden{}} =
                 Library.link_test(tenant, reader, scenario.id, test.id)

        assert {:error, %Ash.Error.Forbidden{}} =
                 Library.unlink(tenant, reader, spec.id, :pipeline, pipeline.id)

        assert view!(ctx, spec).spec.summary == spec.summary
      end
    end

    test "an API key is held to its own role", ctx do
      spec = spec!(ctx)
      tenant = ctx.tenant.id
      viewer_key = TestHelpers.member_with_key(ctx.tenant, :tenant_admin, :log_viewer)
      admin_key = TestHelpers.member_with_key(ctx.tenant, :tenant_admin)

      assert {:ok, [_]} = Library.list(tenant, viewer_key)

      assert {:error, %Ash.Error.Forbidden{}} =
               Library.add_feature(tenant, viewer_key, spec.id, "Mine")

      assert {:ok, _} = Library.add_feature(tenant, admin_key, spec.id, "Cancelling")
      assert {:ok, _} = Library.create(tenant, admin_key, %{name: "Orders"})
    end

    test "the system actor writes: an import, the assistant's host", ctx do
      system = Alternera.SystemActor.new()

      assert {:ok, view} = Library.write_document(ctx.tenant.id, system, @document)
      assert [%{user_id: nil}] = versions(Spec, view.spec.id, ctx.tenant)
    end
  end

  describe "the tenant boundary" do
    setup do
      other = TestHelpers.create_tenant()
      %{other: other, outsider: member(other, "tenant_admin")}
    end

    test "another tenant's admin neither reads nor writes", ctx do
      spec = spec!(ctx)
      scenario = scenario!(ctx, spec, "Accepting", "A quotation is accepted")

      # Within their own tenant the spec is not there.
      assert {:ok, []} = Library.list(ctx.other.id, ctx.outsider)
      assert {:ok, nil} = Library.get(ctx.other.id, ctx.outsider, spec.id)

      assert {:error, :not_found} =
               Library.update(ctx.other.id, ctx.outsider, spec.id, %{summary: "Mine"})

      assert {:error, :not_found} =
               Library.update_scenario(ctx.other.id, ctx.outsider, scenario.id, %{text: "Mine"})

      assert {:error, :not_found} =
               Library.write_document(ctx.other.id, ctx.outsider, %{id: spec.id, name: "Mine"})

      # Naming the tenant they are no member of gives them nothing either.
      assert {:ok, []} = Library.list(ctx.tenant.id, ctx.outsider)
      assert {:ok, nil} = Library.get(ctx.tenant.id, ctx.outsider, spec.id)
      assert {:ok, []} = Library.for_pipeline(ctx.tenant.id, ctx.outsider, Ecto.UUID.generate())

      assert {:error, :not_found} =
               Library.update(ctx.tenant.id, ctx.outsider, spec.id, %{summary: "Mine"})

      assert {:error, %Ash.Error.Forbidden{}} =
               Library.create(ctx.tenant.id, ctx.outsider, %{name: "Mine"})

      assert view!(ctx, spec).spec.summary == spec.summary
    end

    test "a spec links nothing of another tenant", ctx do
      spec = spec!(ctx)
      scenario = scenario!(ctx, spec, "Accepting", "A quotation is accepted")
      tenant = ctx.tenant.id

      {:ok, theirs} = Systems.create(ctx.other.id, ctx.outsider, %{key: "erp", name: "Their ERP"})
      their_pipeline = pipeline!(ctx.other, "their-pipeline")
      their_test = pipeline_test!(their_pipeline, "their test")

      assert {:error, %Ash.Error.Invalid{}} =
               Library.link(tenant, ctx.admin, spec.id, :system, theirs.id)

      assert {:error, %Ash.Error.Invalid{}} =
               Library.link(tenant, ctx.admin, spec.id, :pipeline, their_pipeline.id)

      assert {:error, %Ash.Error.Invalid{}} =
               Library.link_test(tenant, ctx.admin, scenario.id, their_test.id)

      # A scenario cannot be put under another tenant's spec either.
      their_spec = spec!(%{tenant: ctx.other, admin: ctx.outsider})

      assert {:error, %Ash.Error.Invalid{} = error} =
               Ash.create(
                 Scenario,
                 %{spec_id: their_spec.id, feature: "Accepting", text: "Mine"},
                 action: :add,
                 actor: ctx.admin,
                 tenant: tenant
               )

      assert Library.error_message(error) =~ "is not a spec of the tenant"

      view = view!(ctx, spec)
      assert view.participants == []
      assert view.pipelines == []
    end
  end

  describe "a large spec" do
    setup do
      test_pid = self()
      handler = "specs-library-test-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:alternera, :repo, :query],
        fn _event, _measurements, _metadata, _config ->
          if self() == test_pid, do: Process.put(:queries, Process.get(:queries, 0) + 1)
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
    end

    defp queries(fun) do
      Process.put(:queries, 0)
      result = fun.()
      {result, Process.get(:queries, 0)}
    end

    defp large!(ctx, name, count) do
      scenarios = for n <- 1..count, do: %{text: "Scenario #{n} of #{name}"}

      {:ok, view} =
        Library.write_document(ctx.tenant.id, ctx.admin, %{
          name: name,
          features: [%{name: "All", scenarios: scenarios}]
        })

      pipeline = pipeline!(ctx.tenant, "pipeline-#{name}")
      {:ok, _} = Library.link(ctx.tenant.id, ctx.admin, view.spec.id, :pipeline, pipeline.id)

      for %{scenario: scenario} <- hd(view.features).scenarios do
        test = pipeline_test!(pipeline, "proves #{scenario.text}")
        {:ok, _} = Library.link_test(ctx.tenant.id, ctx.admin, scenario.id, test.id)
        result!(test, :passed)
      end

      view.spec
    end

    test "is read in a number of queries that does not grow with its scenarios", ctx do
      small = large!(ctx, "Small", 2)
      {{:ok, _}, few} = queries(fn -> Library.get(ctx.tenant.id, ctx.admin, small.id) end)

      large = large!(ctx, "Large", 50)
      {{:ok, view}, many} = queries(fn -> Library.get(ctx.tenant.id, ctx.admin, large.id) end)

      assert length(hd(view.features).scenarios) == 50
      assert view.counts.proven == 50
      assert many == few
      assert many <= 8

      {{:ok, [_, _]}, listed} = queries(fn -> Library.list(ctx.tenant.id, ctx.admin) end)
      assert listed <= 8
    end
  end
end
