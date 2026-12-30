defmodule Alternera.Specs.HistoryTest do
  @moduledoc """
  A spec's history against the database: what its versions read as, how
  the changes of one call become one entry, and what an undo puts back or
  refuses.
  """

  use Alternera.DataCase, async: true

  import Alternera.SpecsFixtures

  alias Alternera.Accounts.MemberName
  alias Alternera.Landscape.Systems
  alias Alternera.Specs.Library
  alias Alternera.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    admin = member(tenant, "tenant_admin")

    {:ok, spec} =
      Library.create(tenant.id, admin, %{
        name: "Sales quotations",
        summary: "An accepted quotation becomes a sales order.",
        features: ["Accepting", "Changing"]
      })

    %{tenant: tenant, admin: admin, spec: spec}
  end

  # Entries are told apart by a second without a write, so a test that
  # needs two entries moves the first one's versions back in time.
  defp age(ctx) do
    for table <- ~w(specs_versions spec_scenarios_versions spec_links_versions) do
      Alternera.Repo.query!(
        "UPDATE #{table} SET version_inserted_at = version_inserted_at - interval '10 seconds' WHERE tenant_id = $1",
        [Ecto.UUID.dump!(ctx.tenant.id)]
      )
    end

    :ok
  end

  defp scenario!(ctx, feature, text, attrs \\ %{}) do
    {:ok, scenario} =
      Library.add_scenario(
        ctx.tenant.id,
        ctx.admin,
        ctx.spec.id,
        Map.merge(%{feature: feature, text: text}, attrs)
      )

    scenario
  end

  defp history!(ctx, opts \\ []) do
    {:ok, entries} = Library.history(ctx.tenant.id, ctx.admin, ctx.spec.id, opts)
    entries
  end

  defp kinds(entry), do: Enum.map(entry.changes, & &1.kind)

  defp view!(ctx) do
    {:ok, view} = Library.get(ctx.tenant.id, ctx.admin, ctx.spec.id)
    view
  end

  defp texts(ctx, feature) do
    view = view!(ctx)

    view.features
    |> Enum.find(&(&1.name == feature))
    |> Map.fetch!(:scenarios)
    |> Enum.map(& &1.scenario.text)
  end

  describe "history/4" do
    test "starts with the spec being created, by the one who did", ctx do
      assert [entry] = history!(ctx)
      assert kinds(entry) == [:spec_created]
      assert entry.who == MemberName.shown(ctx.admin)
      refute entry.undoable?
    end

    test "a reworded scenario carries its wording before and after", ctx do
      scenario = scenario!(ctx, "Accepting", "A quotation is accepted")
      age(ctx)

      {:ok, _} =
        Library.update_scenario(ctx.tenant.id, ctx.admin, scenario.id, %{
          text: "An accepted quotation becomes an order",
          given: ["a quotation with rows"]
        })

      assert [entry, _earlier] = history!(ctx)
      assert kinds(entry) == [:scenario_reworded, :scenario_detail_changed]
      [reworded, detail] = entry.changes
      assert reworded.before == "A quotation is accepted"
      assert reworded.after == "An accepted quotation becomes an order"
      assert detail.details == [{"Given", nil, "a quotation with rows"}]
    end

    test "a scenario added among others is one change: the renumbering is left out", ctx do
      scenario!(ctx, "Accepting", "First")
      scenario!(ctx, "Accepting", "Second")
      age(ctx)
      scenario!(ctx, "Accepting", "In front", %{position: 0})

      assert [entry | _] = history!(ctx)
      assert [%{kind: :scenario_added, after: "In front"}] = entry.changes
    end

    test "a renamed feature is one change, its scenarios left out", ctx do
      scenario!(ctx, "Accepting", "First")
      age(ctx)

      {:ok, _} =
        Library.rename_feature(ctx.tenant.id, ctx.admin, ctx.spec.id, "Accepting", "Saying yes")

      assert [entry | _] = history!(ctx)
      assert [%{kind: :feature_renamed, before: "Accepting", after: "Saying yes"}] = entry.changes
    end

    test "features added, removed and put in another order", ctx do
      age(ctx)
      {:ok, _} = Library.add_feature(ctx.tenant.id, ctx.admin, ctx.spec.id, "Refusing")
      age(ctx)

      {:ok, _} =
        Library.reorder_features(ctx.tenant.id, ctx.admin, ctx.spec.id, [
          "Refusing",
          "Accepting",
          "Changing"
        ])

      age(ctx)
      {:ok, _} = Library.remove_feature(ctx.tenant.id, ctx.admin, ctx.spec.id, "Changing")

      assert [removed, reordered, added, _created] = history!(ctx)
      assert [%{kind: :feature_removed, before: "Changing"}] = removed.changes
      assert kinds(reordered) == [:features_reordered]
      assert [%{kind: :feature_added, after: "Refusing"}] = added.changes
    end

    test "scenarios that only change place are one change", ctx do
      scenario!(ctx, "Accepting", "First")
      second = scenario!(ctx, "Accepting", "Second")
      age(ctx)
      {:ok, _} = Library.move_scenario(ctx.tenant.id, ctx.admin, second.id, nil, 0)

      assert [entry | _] = history!(ctx)
      assert [%{kind: :scenarios_reordered, data: %{items: items}}] = entry.changes
      assert length(items) == 2
    end

    test "a question asked and answered, a move to another feature, a removal", ctx do
      scenario = scenario!(ctx, "Accepting", "First")
      age(ctx)
      {:ok, _} = Library.set_question(ctx.tenant.id, ctx.admin, scenario.id, "Which currency?")
      age(ctx)
      {:ok, _} = Library.clear_question(ctx.tenant.id, ctx.admin, scenario.id)
      age(ctx)
      {:ok, _} = Library.move_scenario(ctx.tenant.id, ctx.admin, scenario.id, "Changing")
      age(ctx)
      :ok = Library.remove_scenario(ctx.tenant.id, ctx.admin, scenario.id)

      assert [removed, moved, cleared, asked | _] = history!(ctx)
      assert [%{kind: :scenario_removed, before: "First"}] = removed.changes
      assert kinds(moved) == [:scenario_moved]
      assert [%{kind: :question_cleared, before: "Which currency?"}] = cleared.changes
      assert [%{kind: :question_asked, after: "Which currency?"}] = asked.changes
    end

    test "links, with the name of what is linked and its role", ctx do
      {:ok, system} = Systems.create(ctx.tenant.id, ctx.admin, %{key: "crm", name: "CRM"})
      age(ctx)

      {:ok, _} =
        Library.link(ctx.tenant.id, ctx.admin, ctx.spec.id, :system, system.id, role: "sends")

      age(ctx)

      {:ok, _} =
        Library.link(ctx.tenant.id, ctx.admin, ctx.spec.id, :system, system.id, role: "receives")

      age(ctx)
      :ok = Library.unlink(ctx.tenant.id, ctx.admin, ctx.spec.id, :system, system.id)

      assert [unlinked, role, linked | _] = history!(ctx)
      assert [%{kind: :unlinked, before: "CRM (Receives)"}] = unlinked.changes
      assert [%{kind: :role_changed, before: "Sends", after: "Receives"}] = role.changes
      assert [%{kind: :linked, after: "CRM (Sends)"}] = linked.changes
    end

    test "limit cuts the entries; a log viewer reads; another tenant does not", ctx do
      scenario!(ctx, "Accepting", "First")
      age(ctx)
      scenario!(ctx, "Accepting", "Second")

      assert length(history!(ctx)) == 2
      assert length(history!(ctx, limit: 1)) == 1

      viewer = member(ctx.tenant, "log_viewer")
      assert {:ok, [_, _]} = Library.history(ctx.tenant.id, viewer, ctx.spec.id)

      other = TestHelpers.create_tenant()
      stranger = member(other, "tenant_admin")
      assert {:error, :not_found} = Library.history(other.id, stranger, ctx.spec.id)
    end

    test "takes the same number of queries for one change as for many", ctx do
      test_pid = self()
      handler = "specs-history-test-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:alternera, :repo, :query],
        fn _event, _measurements, _metadata, _config ->
          if self() == test_pid, do: Process.put(:queries, Process.get(:queries, 0) + 1)
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      count = fn ->
        Process.put(:queries, 0)
        history!(ctx, limit: :all)
        Process.get(:queries, 0)
      end

      scenario!(ctx, "Accepting", "First")
      few = count.()

      for n <- 1..12 do
        age(ctx)
        scenario!(ctx, "Changing", "Scenario #{n}")
      end

      assert length(history!(ctx, limit: :all)) == 13
      assert count.() == few
    end
  end

  describe "undo/4" do
    defp undo(ctx, entry, actor \\ nil),
      do: Library.undo(ctx.tenant.id, actor || ctx.admin, ctx.spec.id, entry)

    test "a reworded scenario gets its earlier wording, and the undo is in the history", ctx do
      scenario = scenario!(ctx, "Accepting", "First", %{given: ["a quotation"]})
      age(ctx)

      {:ok, _} =
        Library.update_scenario(ctx.tenant.id, ctx.admin, scenario.id, %{
          text: "Reworded",
          given: []
        })

      [entry | _] = history!(ctx)
      age(ctx)
      assert {:ok, []} = undo(ctx, entry)

      assert texts(ctx, "Accepting") == ["First"]
      assert [%{changes: [%{kind: :scenario_reworded, after: "First"} | _]} | _] = history!(ctx)
    end

    test "is refused when the scenario was changed again since", ctx do
      scenario = scenario!(ctx, "Accepting", "First")
      age(ctx)
      {:ok, _} = Library.update_scenario(ctx.tenant.id, ctx.admin, scenario.id, %{text: "Second"})
      [entry | _] = history!(ctx)
      age(ctx)
      {:ok, _} = Library.update_scenario(ctx.tenant.id, ctx.admin, scenario.id, %{text: "Third"})

      assert {:error, "The scenario was changed again since" <> _} = undo(ctx, entry)
      assert texts(ctx, "Accepting") == ["Third"]
    end

    test "a removed scenario comes back under its feature, without its tests", ctx do
      scenario!(ctx, "Accepting", "Stays")

      scenario =
        scenario!(ctx, "Accepting", "Comes back", %{
          given: ["g"],
          when: "w",
          then: ["t"],
          question: "q?"
        })

      age(ctx)
      :ok = Library.remove_scenario(ctx.tenant.id, ctx.admin, scenario.id)
      [entry | _] = history!(ctx)
      age(ctx)

      assert {:ok, [note]} = undo(ctx, entry)
      assert note =~ "links to tests"
      assert texts(ctx, "Accepting") == ["Stays", "Comes back"]

      back = view!(ctx).features |> hd() |> Map.fetch!(:scenarios) |> List.last()
      assert back.scenario.id != scenario.id
      assert %{given: ["g"], when: "w", then: ["t"], question: "q?"} = back.scenario
    end

    test "a removed scenario is refused when its feature is gone", ctx do
      scenario = scenario!(ctx, "Changing", "Comes back")
      age(ctx)
      :ok = Library.remove_scenario(ctx.tenant.id, ctx.admin, scenario.id)
      [entry | _] = history!(ctx)
      age(ctx)
      {:ok, _} = Library.remove_feature(ctx.tenant.id, ctx.admin, ctx.spec.id, "Changing")

      assert {:error, "The feature Changing is gone" <> _} = undo(ctx, entry)
    end

    test "an added scenario is removed", ctx do
      age(ctx)
      scenario!(ctx, "Accepting", "Added")
      [entry | _] = history!(ctx)

      assert {:ok, []} = undo(ctx, entry)
      assert texts(ctx, "Accepting") == []
    end

    test "name, summary and features are restored", ctx do
      age(ctx)
      {:ok, _} = Library.update(ctx.tenant.id, ctx.admin, ctx.spec.id, %{name: "Quotes"})
      [renamed | _] = history!(ctx)
      age(ctx)

      {:ok, _} =
        Library.rename_feature(ctx.tenant.id, ctx.admin, ctx.spec.id, "Changing", "Editing")

      [feature | _] = history!(ctx)
      age(ctx)
      {:ok, _} = Library.remove_feature(ctx.tenant.id, ctx.admin, ctx.spec.id, "Accepting")
      [removed | _] = history!(ctx)
      age(ctx)

      assert {:ok, []} = undo(ctx, removed)
      age(ctx)
      assert {:ok, []} = undo(ctx, feature)
      age(ctx)
      assert {:ok, []} = undo(ctx, renamed)

      view = view!(ctx)
      assert view.spec.name == "Sales quotations"
      assert view.spec.features == ["Accepting", "Changing"]
    end

    test "a moved scenario goes back to its feature and place", ctx do
      scenario = scenario!(ctx, "Accepting", "First")
      scenario!(ctx, "Accepting", "Second")
      age(ctx)
      {:ok, _} = Library.move_scenario(ctx.tenant.id, ctx.admin, scenario.id, "Changing")
      [entry | _] = history!(ctx)
      age(ctx)

      assert {:ok, []} = undo(ctx, entry)
      assert texts(ctx, "Accepting") == ["First", "Second"]
      assert texts(ctx, "Changing") == []
    end

    test "a link is removed again, an unlinked system linked again with its role", ctx do
      {:ok, system} = Systems.create(ctx.tenant.id, ctx.admin, %{key: "crm", name: "CRM"})
      age(ctx)

      {:ok, _} =
        Library.link(ctx.tenant.id, ctx.admin, ctx.spec.id, :system, system.id, role: "sends")

      [linked | _] = history!(ctx)
      age(ctx)
      assert {:ok, []} = undo(ctx, linked)
      assert view!(ctx).participants == []

      [unlinked | _] = history!(ctx)
      age(ctx)
      assert {:ok, []} = undo(ctx, unlinked)
      assert [%{name: "CRM", role: "sends"}] = view!(ctx).participants
    end

    test "an unlinked pipeline is linked again, with a note about its tests", ctx do
      pipeline = pipeline!(ctx.tenant, "Quotation to ERP")
      {:ok, _} = Library.link(ctx.tenant.id, ctx.admin, ctx.spec.id, :pipeline, pipeline.id)
      age(ctx)
      :ok = Library.unlink(ctx.tenant.id, ctx.admin, ctx.spec.id, :pipeline, pipeline.id)
      [entry | _] = history!(ctx)

      assert {:ok, [note]} = undo(ctx, entry)
      assert note =~ "link them again"
      assert [%{name: "Quotation to ERP"}] = view!(ctx).pipelines
    end

    test "a developer undoes; a log viewer may not; creating the spec is not undone", ctx do
      age(ctx)
      scenario!(ctx, "Accepting", "Added")
      [entry, created] = history!(ctx)

      assert {:error, %Ash.Error.Forbidden{}} = undo(ctx, entry, member(ctx.tenant, "log_viewer"))
      assert texts(ctx, "Accepting") == ["Added"]

      assert {:error, "Creating the spec" <> _} = undo(ctx, created)
      assert {:error, :not_found} = undo(ctx, Ecto.UUID.generate())

      assert {:ok, []} = undo(ctx, entry.id, member(ctx.tenant, "developer"))
      assert texts(ctx, "Accepting") == []
    end
  end

  describe "flows and data rows" do
    setup ctx do
      tenant = ctx.tenant.id
      {:ok, crm} = Systems.create(tenant, ctx.admin, %{key: "crm", name: "CRM"})
      {:ok, erp} = Systems.create(tenant, ctx.admin, %{key: "erp", name: "ERP"})
      {:ok, _} = Library.link(tenant, ctx.admin, ctx.spec.id, :system, crm.id, role: "sends")
      {:ok, _} = Library.link(tenant, ctx.admin, ctx.spec.id, :system, erp.id, role: "receives")
      pipeline = pipeline!(ctx.tenant, "Quotation to ERP")
      age(ctx)
      %{crm: crm, erp: erp, pipeline: pipeline}
    end

    defp flow!(ctx, row, index \\ nil) do
      {:ok, flow} = Library.put_flow(ctx.tenant.id, ctx.admin, ctx.spec.id, row, index)
      flow
    end

    defp data!(ctx, row) do
      {:ok, data} = Library.put_data_row(ctx.tenant.id, ctx.admin, ctx.spec.id, row)
      data
    end

    test "a flow added, changed and removed is an entry each, with what changed in words", ctx do
      flow = flow!(ctx, %{name: "Create", from: [ctx.crm.id], to: [ctx.erp.id]})
      age(ctx)

      flow!(ctx, %{
        "id" => flow["id"],
        "name" => "Create a quotation",
        "from" => [ctx.crm.id],
        "to" => [],
        "pipeline_id" => ctx.pipeline.id
      })

      age(ctx)
      {:ok, _} = Library.remove_flow(ctx.tenant.id, ctx.admin, ctx.spec.id, flow["id"])

      assert [removed, changed, added | _] = history!(ctx)

      assert [%{kind: :flow_added, what: "Added the flow", after: "Create"}] = added.changes
      assert added.undoable?

      assert [%{kind: :flow_changed, what: "Changed the flow Create", details: details}] =
               changed.changes

      assert details == [
               {"Name", "Create", "Create a quotation"},
               {"To", "ERP", "Alternera itself"},
               {"Pipeline", nil, "Quotation to ERP"}
             ]

      assert [%{kind: :flow_removed, what: "Removed the flow", before: "Create a quotation"}] =
               removed.changes
    end

    test "a data row added, changed and removed is an entry each", ctx do
      row = data!(ctx, %{what: "Head", from: "CRM"})
      age(ctx)
      data!(ctx, %{"id" => row["id"], "what" => "Head", "from" => "CRM", "to" => "ERP"})
      age(ctx)
      {:ok, _} = Library.remove_data_row(ctx.tenant.id, ctx.admin, ctx.spec.id, row["id"])

      assert [removed, changed, added | _] = history!(ctx)
      assert [%{kind: :data_row_added, what: "Added the data row", after: "Head"}] = added.changes

      assert [
               %{
                 kind: :data_row_changed,
                 what: "Changed the data row Head",
                 details: [{"To", nil, "ERP"}]
               }
             ] = changed.changes

      assert [%{kind: :data_row_removed, before: "Head"}] = removed.changes
    end

    test "the same rows in another order, or saved as they are, are no entry", ctx do
      one = flow!(ctx, %{name: "One"})
      two = flow!(ctx, %{name: "Two"})
      age(ctx)
      count = length(history!(ctx))

      {:ok, _} = Library.set_flows(ctx.tenant.id, ctx.admin, ctx.spec.id, [two, one])
      {:ok, _} = Library.set_flows(ctx.tenant.id, ctx.admin, ctx.spec.id, [two, one])

      assert length(history!(ctx)) == count
    end

    test "an added flow is removed again, a removed one returns with its id in its place", ctx do
      one = flow!(ctx, %{name: "One", from: [ctx.crm.id]})
      age(ctx)
      two = flow!(ctx, %{name: "Two"})
      [added | _] = history!(ctx)
      age(ctx)

      assert {:ok, []} = undo(ctx, added)
      assert view!(ctx).flows == [one]
      age(ctx)

      # The undo is an entry, and undoing it puts the flow back.
      [removed | _] = history!(ctx)
      assert kinds(removed) == [:flow_removed]
      assert {:ok, []} = undo(ctx, removed)
      assert view!(ctx).flows == [one, two]
      age(ctx)

      {:ok, _} = Library.remove_flow(ctx.tenant.id, ctx.admin, ctx.spec.id, one["id"])
      [removed | _] = history!(ctx)
      age(ctx)
      assert {:ok, []} = undo(ctx, removed)
      assert view!(ctx).flows == [one, two]
    end

    test "a changed flow gets what it said before, unless it was changed again", ctx do
      flow = flow!(ctx, %{name: "Create", from: [ctx.crm.id]})
      age(ctx)
      flow!(ctx, %{"id" => flow["id"], "name" => "Create a quotation"})
      [changed | _] = history!(ctx)
      age(ctx)
      flow!(ctx, %{"id" => flow["id"], "name" => "Create it"})
      age(ctx)

      assert {:error, "The flow was changed again or is gone: undo the later change first."} =
               undo(ctx, changed)

      [latest | _] = history!(ctx)
      assert {:ok, []} = undo(ctx, latest)
      age(ctx)
      assert {:ok, []} = undo(ctx, changed)
      assert view!(ctx).flows == [flow]
    end

    test "a data row is put back as it was", ctx do
      row = data!(ctx, %{what: "Head", from: "CRM"})
      age(ctx)
      data!(ctx, %{"id" => row["id"], "what" => "Quotation head"})
      [changed | _] = history!(ctx)
      age(ctx)
      assert {:ok, []} = undo(ctx, changed)
      assert view!(ctx).data_rows == [row]
      age(ctx)

      {:ok, _} = Library.remove_data_row(ctx.tenant.id, ctx.admin, ctx.spec.id, row["id"])
      [removed | _] = history!(ctx)
      age(ctx)
      assert {:ok, []} = undo(ctx, removed)
      assert view!(ctx).data_rows == [row]
    end

    test "an unlinked system takes its flows and data rows in one entry, and its undo returns all",
         ctx do
      flow = flow!(ctx, %{name: "Create", from: [ctx.crm.id], to: [ctx.erp.id]})
      kept = flow!(ctx, %{name: "Check", to: [ctx.erp.id]})
      row = data!(ctx, %{what: "Head", from: "CRM", to: "ERP"})
      age(ctx)

      :ok = Library.unlink(ctx.tenant.id, ctx.admin, ctx.spec.id, :system, ctx.crm.id)
      assert view!(ctx).flows == [kept]
      assert view!(ctx).data_rows == []

      [unlinked | _] = history!(ctx)
      assert Enum.sort(kinds(unlinked)) == [:data_row_removed, :flow_removed, :unlinked]
      age(ctx)

      assert {:ok, []} = undo(ctx, unlinked)
      view = view!(ctx)
      assert view.flows == [flow, kept]
      assert view.data_rows == [row]

      assert Enum.sort(Enum.map(view.systems, &{&1.name, &1.role})) ==
               [{"CRM", "sends"}, {"ERP", "receives"}]
    end

    test "undoing a link is refused while a flow added since names the system", ctx do
      flow = flow!(ctx, %{name: "Create", from: [ctx.crm.id]})
      age(ctx)

      linked =
        Enum.find(history!(ctx), fn entry ->
          Enum.any?(entry.changes, &(&1.kind == :linked and &1.after =~ "CRM"))
        end)

      assert {:error, error} = undo(ctx, linked)
      assert Library.error_message(error) =~ "CRM is used by the flow Create"
      assert view!(ctx).flows == [flow]
      assert Enum.any?(view!(ctx).systems, &(&1.name == "CRM"))
    end

    test "a removed flow whose system is no longer linked is refused with a sentence", ctx do
      flow = flow!(ctx, %{name: "Create", from: [ctx.crm.id]})
      age(ctx)
      {:ok, _} = Library.remove_flow(ctx.tenant.id, ctx.admin, ctx.spec.id, flow["id"])
      [removed | _] = history!(ctx)
      age(ctx)
      :ok = Library.unlink(ctx.tenant.id, ctx.admin, ctx.spec.id, :system, ctx.crm.id)
      age(ctx)

      assert {:error, error} = undo(ctx, removed)
      assert Library.error_message(error) =~ "name a system that is not linked to the spec"
      assert view!(ctx).flows == []
    end
  end

  describe "revise_scenario/4" do
    test "saves the content and the feature together", ctx do
      scenario = scenario!(ctx, "Accepting", "First")

      assert {:ok, _} =
               Library.revise_scenario(ctx.tenant.id, ctx.admin, scenario.id, %{
                 "text" => "Reworded",
                 "question" => "Which currency?",
                 "feature" => "Changing"
               })

      assert texts(ctx, "Changing") == ["Reworded"]
    end

    test "saves nothing when the feature is refused", ctx do
      scenario = scenario!(ctx, "Accepting", "First")

      assert {:error, _} =
               Library.revise_scenario(ctx.tenant.id, ctx.admin, scenario.id, %{
                 text: "Reworded",
                 feature: "No such feature"
               })

      assert texts(ctx, "Accepting") == ["First"]
    end
  end
end
