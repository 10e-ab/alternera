defmodule Alternera.ExportImport.AlertImportTest do
  @moduledoc """
  Alerts travel with the requests and the watched rules' settings with
  every Export all (format version 25, plan 072 phase 6): an alert lands on
  the target's system with its number, its timeline and who has it; a
  rule's setting is written over the target's; an import run twice leaves
  the alerts; one whose system is nowhere is refused, not the import. The
  Solved before entries travel with the alerts: sections, state, uses and
  system, the uses pointing at the alerts as imported.

  The rules have their own tick, follow the mode and need a tenant admin;
  the alerts and entries have theirs, apart from the requests, and under
  the modes that update are brought up to the file. What a document names
  by id in the source (a pipeline, an own rule, a person, a user) is the
  target's of that name, or left unset with a warning.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Alerts.{About, Book, Settings, SolvedBefore, WatchRule, WatchRuleSystem}
  alias Alternera.ExportImport.{AlertRecords, Archive, Importer, TenantResources}
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Systems
  alias Alternera.PipelineFactory
  alias Alternera.SystemActor
  alias Alternera.TestHelpers

  setup do
    source = TestHelpers.create_tenant()
    target = TestHelpers.create_tenant()
    source_admin = admin(source)
    target_admin = admin(target)
    # Who has an alert, and who wrote or checked an entry, is a member of
    # the target: only a member is named there.
    TestHelpers.create_membership(source_admin, target, "log_viewer")

    {:ok, erp} = Systems.create(source.id, source_admin, %{key: "erp", name: "ERP"})
    {:ok, _} = Systems.create(target.id, target_admin, %{key: "erp", name: "ERP"})

    {:ok, open, :new} =
      Book.raise_alert(erp.tenant_id, [About.system(erp)], SystemActor.new(), %{
        "title" => "Orders fail",
        "summary" => "Half the calls are refused.",
        "raised_by_kind" => :person
      })

    {:ok, _} = Book.take(open, source_admin, source_admin)
    {:ok, _} = Book.note(open, source_admin, "Called the vendor.", "On the phone")

    {:ok, ended, :new} =
      Book.raise_alert(erp.tenant_id, [About.system(erp)], SystemActor.new(), %{
        "title" => "Slow answers",
        "raised_by_kind" => :person
      })

    {:ok, _} = Book.end_alert(ended, SystemActor.new(), "It recovered.")

    {:ok, _} =
      Settings.set_rule(source.id, SystemActor.new(), "slow", %{
        enabled: false,
        settings: %{"times" => "5"},
        urgency: :high
      })

    {:ok, _} =
      Settings.set_rule_system(source.id, SystemActor.new(), "failing", erp.id, %{
        settings: %{"share" => "50"},
        note: "Fails a share on purpose"
      })

    {:ok, _} =
      Settings.create_own_rule(source.id, source_admin, %{
        name: "Stock 404s",
        system_id: erp.id,
        conditions: [%{"type" => "path", "operator" => "starts_with", "pattern" => "/api/stock"}],
        compare: :more,
        amount: 3,
        unit: :calls,
        answer: :status,
        status: 404,
        window: 10,
        enabled: false
      })

    %{source: source, target: target, source_admin: source_admin, target_admin: target_admin}
  end

  defp admin(tenant) do
    user = TestHelpers.create_user(%{})
    TestHelpers.create_membership(user, tenant, "tenant_admin")
    %{user | current_tenant_id: tenant.id}
  end

  defp member(tenant, role) do
    user = TestHelpers.create_user(%{})
    TestHelpers.create_membership(user, tenant, role)
    %{user | current_tenant_id: tenant.id}
  end

  defp export!(tenant) do
    {:ok, alerts} = AlertRecords.export(tenant.id)
    {:ok, resources} = TenantResources.export(tenant.id)

    {:ok, zip} =
      Archive.create_archive([], [], tenant, intake_records: alerts, tenant_resources: resources)

    zip
  end

  test "alerts, their timelines, holders and the rules' settings land on the target", ctx do
    zip = export!(ctx.source)

    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :create_only)
    assert preview.valid, inspect(preview.errors)
    assert preview.summary.alerts.create == 2, inspect(preview.warnings)
    assert preview.summary.alert_rules.create == 3, inspect(preview.summary.alert_rules)

    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :create_only)
    assert results.alerts.created == 2, inspect(results.alerts)
    assert results.alert_rules.created == 3, inspect(results.alert_rules)

    {:ok, alerts} = Book.list(ctx.target.id, ctx.target_admin)
    assert alerts |> Enum.map(& &1.number) |> Enum.sort() == [1, 2]

    {:ok, open} =
      Book.get(
        ctx.target.id,
        ctx.target_admin,
        Enum.find(alerts, &(&1.title == "Orders fail")).id
      )

    assert open.state == :open
    assert open.summary == "Half the calls are refused."
    assert open.holder_id == ctx.source_admin.id
    {:ok, target_erp} = Systems.get(ctx.target.id, ctx.target_admin, "erp")
    target_erp_id = target_erp.id
    assert [%{"kind" => "system", "ref" => ^target_erp_id, "name" => "ERP"}] = open.about
    assert open.about_refs == ["system:" <> target_erp_id]
    assert Enum.map(open.events, & &1.kind) == [:raised, :taken, :note]
    assert Enum.find(open.events, &(&1.kind == :note)).detail == "On the phone"

    over = Enum.find(alerts, &(&1.title == "Slow answers"))
    assert over.state == :over
    assert over.ended_how == "It recovered."

    {:ok, rules} = Settings.rules(ctx.target.id, ctx.target_admin)

    assert %{enabled: false, urgency: :high, numbers: %{"times" => 5}} =
             Enum.find(rules, &(&1.id == "slow"))

    assert %{
             systems: [
               %{system_name: "ERP", numbers: %{"share" => 50}, note: "Fails a share on purpose"}
             ]
           } =
             Enum.find(rules, &(&1.id == "failing"))

    {:ok, [own]} = Settings.own_rules(ctx.target.id, ctx.target_admin)
    assert %{name: "Stock 404s", status: 404, enabled: false} = own
    assert [%{"type" => "path", "pattern" => "/api/stock"}] = own.conditions
    assert own.system_id

    {:ok, again} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    assert again.alerts.unchanged == 2, inspect(again.alerts)
    assert again.alert_rules.unchanged == 3, inspect(again.alert_rules)
  end

  test "a system a rule is switched off for stays switched off", ctx do
    {:ok, erp} = Systems.get(ctx.source.id, ctx.source_admin, "erp")

    {:ok, _} =
      Settings.set_rule_system(ctx.source.id, SystemActor.new(), "failing", erp.id, %{
        watched: false,
        note: "Being replaced"
      })

    {:ok, docs} = AlertRecords.export(ctx.source.id)

    assert %{"systems" => [%{"system" => "erp", "watched" => false}]} =
             Enum.find(docs.alert_rules, &(&1["rule"] == "failing"))

    # A watched place says nothing: that is what the import assumes.
    {:ok, _} = Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only)
    {:ok, rules} = Settings.rules(ctx.target.id, ctx.target_admin)

    assert %{systems: [%{system_name: "ERP", watched: false, note: "Being replaced"}]} =
             Enum.find(rules, &(&1.id == "failing"))

    {:ok, again} = Importer.apply_import(export!(ctx.source), ctx.target.id, :update_existing)
    assert again.alert_rules.unchanged == 3, inspect(again.alert_rules)
  end

  test "an alert's urgency travels", ctx do
    {:ok, erp} = Systems.get(ctx.source.id, ctx.source_admin, "erp")

    {:ok, _high, :new} =
      Book.raise_alert(erp.tenant_id, [About.system(erp)], SystemActor.new(), %{
        "title" => "Payments down",
        "raised_by_kind" => :person,
        "urgency" => :high
      })

    {:ok, docs} = AlertRecords.export(ctx.source.id)
    assert %{"urgency" => "high"} = Enum.find(docs.alerts, &(&1["title"] == "Payments down"))
    assert %{"urgency" => "normal"} = Enum.find(docs.alerts, &(&1["title"] == "Orders fail"))

    {:ok, results} = Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only)
    assert results.alerts.created == 3, inspect(results.alerts)

    {:ok, alerts} = Book.list(ctx.target.id, ctx.target_admin)
    assert %{urgency: :high} = Enum.find(alerts, &(&1.title == "Payments down"))
    assert %{urgency: :normal} = Enum.find(alerts, &(&1.title == "Orders fail"))
  end

  test "an alert takes the next number when the target has its number", ctx do
    {:ok, erp} = Systems.get(ctx.target.id, ctx.target_admin, "erp")

    {:ok, _, :new} =
      Book.raise_alert(erp.tenant_id, [About.system(erp)], SystemActor.new(), %{
        "title" => "Already here",
        "raised_by_kind" => :person
      })

    {:ok, results} = Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only)
    assert results.alerts.created == 2, inspect(results.alerts)

    {:ok, alerts} = Book.list(ctx.target.id, ctx.target_admin)
    assert alerts |> Enum.map(& &1.number) |> Enum.sort() == [1, 2, 3]
  end

  test "an alert whose system is nowhere is refused", ctx do
    lost = %{
      "id" => Ecto.UUID.generate(),
      "number" => 7,
      "title" => "Lost",
      "key" => "Lost",
      "about" => [%{"kind" => "system", "key" => "gone", "name" => "Gone"}]
    }

    results = AlertRecords.apply(%{}, [lost], [], [], ctx.target.id)
    assert results.alerts.failed == 1
    assert [error] = results.alerts.errors
    assert error =~ "its system gone is neither here nor in the file"
  end

  test "a Solved before entry comes over with its sections, state, uses and system", ctx do
    {:ok, erp} = Systems.get(ctx.source.id, ctx.source_admin, "erp")
    {:ok, alerts} = Book.list(ctx.source.id, ctx.source_admin)
    alert = Enum.find(alerts, &(&1.title == "Orders fail"))

    {:ok, entry} =
      SolvedBefore.write(ctx.source.id, ctx.source_admin, %{
        title: "Orders fail when the vendor throttles",
        system_id: erp.id,
        todo: "a\nb",
        state: :published,
        shows_on: ["k"]
      })

    {:ok, _} = SolvedBefore.record_use(entry, ctx.source_admin, alert, true)

    zip = export!(ctx.source)

    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :create_only)
    assert preview.valid, inspect(preview.errors)
    assert preview.summary.alert_entries.create == 1, inspect(preview.warnings)

    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :create_only)
    assert results.alert_entries.created == 1, inspect(results.alert_entries)
    assert results.alert_entries.warnings == []

    {:ok, [copy]} = SolvedBefore.list(ctx.target.id, ctx.target_admin)
    assert copy.title == "Orders fail when the vendor throttles"
    assert copy.todo == "a\nb"
    assert copy.state == :published
    assert copy.number == entry.number
    assert copy.system.key == "erp"
    assert copy.system_id != erp.id
    assert copy.written_by_id == ctx.source_admin.id
    assert copy.checked_by_id == ctx.source_admin.id
    assert "k" in copy.shows_on
    assert length(copy.history) >= 2

    {:ok, target_alerts} = Book.list(ctx.target.id, ctx.target_admin)
    target_alert = Enum.find(target_alerts, &(&1.title == "Orders fail"))
    assert [%{"helped" => true, "alert_id" => alert_id}] = copy.uses
    assert alert_id == target_alert.id

    {:ok, again} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    assert again.alert_entries.unchanged == 1, inspect(again.alert_entries)
    assert {:ok, [_]} = SolvedBefore.list(ctx.target.id, ctx.target_admin)
  end

  test "an entry whose system is nowhere comes in with no system and a warning", ctx do
    lost = %{
      "id" => Ecto.UUID.generate(),
      "number" => 3,
      "title" => "Lost",
      "system" => "gone",
      "state" => "draft"
    }

    results = AlertRecords.apply(%{}, [], [], [lost], ctx.target.id)
    assert results.alert_entries.created == 1, inspect(results.alert_entries)
    assert [warning] = results.alert_entries.warnings
    assert warning =~ "its system gone is neither here nor in the file"

    {:ok, [entry]} = SolvedBefore.list(ctx.target.id, ctx.target_admin)
    assert entry.system_id == nil
    assert entry.number == 3
  end

  # ---- Alert rules: their own tick, the mode and the role ---------------------

  describe "alert rules" do
    setup ctx do
      {:ok, _} =
        Settings.set_rule(ctx.target.id, SystemActor.new(), "slow", %{
          enabled: true,
          settings: %{"times" => "9"}
        })

      {:ok, erp} = Systems.get(ctx.target.id, ctx.target_admin, "erp")

      {:ok, _} =
        Settings.create_own_rule(ctx.target.id, ctx.target_admin, %{
          name: "Stock 404s",
          system_id: erp.id,
          compare: :more,
          amount: 99,
          unit: :calls,
          answer: :any,
          window: 10
        })

      :ok
    end

    test "Create only leaves a rule setting and an own rule the target has alone", ctx do
      zip = export!(ctx.source)

      {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :create_only)
      assert %{create: 1, update: 0, skip: 2} = preview.summary.alert_rules

      {:ok, results} = Importer.apply_import(zip, ctx.target.id, :create_only)
      assert %{created: 1, updated: 0, unchanged: 2} = results.alert_rules

      {:ok, rules} = Settings.rules(ctx.target.id, ctx.target_admin)
      assert %{enabled: true, numbers: %{"times" => 9}} = Enum.find(rules, &(&1.id == "slow"))
      {:ok, [own]} = Settings.own_rules(ctx.target.id, ctx.target_admin)
      assert own.amount == 99

      # The other modes write the file's over them.
      {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :update_existing)
      assert %{create: 0, update: 2, skip: 1} = preview.summary.alert_rules

      {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)
      assert %{updated: 2, unchanged: 1} = results.alert_rules
      {:ok, [own]} = Settings.own_rules(ctx.target.id, ctx.target_admin)
      assert own.amount == 3
    end

    test "unticked, no rule is written or counted", ctx do
      zip = export!(ctx.source)
      opts = [include_alert_rules: false]

      {:ok, preview} = Importer.validate(zip, ctx.target.id, [mode: :overwrite_all] ++ opts)
      refute Map.has_key?(preview.summary, :alert_rules)
      assert preview.summary.alerts.create == 2
      assert :alert_rules in preview.work_groups

      {:ok, results} = Importer.apply_import(zip, ctx.target.id, :overwrite_all, opts)
      refute Map.has_key?(results, :alert_rules)
      assert results.alerts.created == 2

      {:ok, rules} = Settings.rules(ctx.target.id, ctx.target_admin)
      assert %{enabled: true, numbers: %{"times" => 9}} = Enum.find(rules, &(&1.id == "slow"))
    end

    test "an importer who is no tenant admin skips them, with a warning", ctx do
      zip = export!(ctx.source)
      opts = [actor: member(ctx.target, "test_admin")]

      {:ok, preview} = Importer.validate(zip, ctx.target.id, [mode: :overwrite_all] ++ opts)
      assert %{create: 0, update: 0, skip: 3} = preview.summary.alert_rules
      assert Enum.any?(preview.warnings, &(&1 =~ "needs the tenant admin role"))

      {:ok, results} = Importer.apply_import(zip, ctx.target.id, :overwrite_all, opts)
      assert %{created: 0, updated: 0, skipped: 3, failed: 0} = results.alert_rules
      assert [warning] = results.alert_rules.warnings
      assert warning =~ "needs the tenant admin role"
      # The alerts need no role.
      assert results.alerts.created == 2

      {:ok, rules} = Settings.rules(ctx.target.id, ctx.target_admin)
      assert %{enabled: true, numbers: %{"times" => 9}} = Enum.find(rules, &(&1.id == "slow"))
      {:ok, [own]} = Settings.own_rules(ctx.target.id, ctx.target_admin)
      assert own.amount == 99

      # A tenant admin writes them.
      {:ok, results} =
        Importer.apply_import(zip, ctx.target.id, :overwrite_all, actor: ctx.target_admin)

      assert %{created: 1, updated: 2, skipped: 0} = results.alert_rules
    end
  end

  # ---- Alerts and entries the target has, under the modes that update ---------

  test "an alert the target has is brought up to date, its own events kept", ctx do
    {:ok, _} = Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only)

    {:ok, alerts} = Book.list(ctx.source.id, ctx.source_admin)
    open = Enum.find(alerts, &(&1.title == "Orders fail"))
    {:ok, _} = Book.note(open, ctx.source_admin, "The vendor fixed it.")
    {:ok, open} = Book.get(ctx.source.id, ctx.source_admin, open.id)
    {:ok, _} = Book.end_alert(open, ctx.source_admin, "Fixed by the vendor.")

    {:ok, target_alerts} = Book.list(ctx.target.id, ctx.target_admin)
    copy = Enum.find(target_alerts, &(&1.title == "Orders fail"))
    {:ok, _} = Book.note(copy, ctx.target_admin, "Written on the target only.")

    zip = export!(ctx.source)

    # Create only leaves it.
    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :create_only)
    assert %{create: 0, update: 0, skip: 2} = preview.summary.alerts
    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :create_only)
    assert %{updated: 0, unchanged: 2} = results.alerts
    {:ok, still} = Book.get(ctx.target.id, ctx.target_admin, copy.id)
    assert still.state == :open

    # Update existing counts it changed, and only it.
    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :update_existing)
    assert %{create: 0, update: 1, skip: 1} = preview.summary.alerts

    assert Enum.any?(
             preview.changes,
             &(&1.resource_type == "alert" and &1.action == :update and &1.name =~ "Orders fail")
           )

    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    assert %{created: 0, updated: 1, unchanged: 1, failed: 0} = results.alerts

    {:ok, now} = Book.get(ctx.target.id, ctx.target_admin, copy.id)
    assert now.state == :over
    assert now.ended_how == "Fixed by the vendor."
    assert now.ended_at
    texts = Enum.map(now.events, & &1.text)
    assert "The vendor fixed it." in texts
    assert "Written on the target only." in texts
    assert Enum.count(now.events, &(&1.kind == :raised)) == 1

    # Nothing left to bring over.
    {:ok, again} = Importer.apply_import(zip, ctx.target.id, :overwrite_all)
    assert %{updated: 0, unchanged: 2} = again.alerts
  end

  test "an entry the target has is brought up to date, its own uses kept", ctx do
    {:ok, erp} = Systems.get(ctx.source.id, ctx.source_admin, "erp")
    {:ok, alerts} = Book.list(ctx.source.id, ctx.source_admin)
    [first, second] = Enum.sort_by(alerts, & &1.number)

    {:ok, entry} =
      SolvedBefore.write(ctx.source.id, ctx.source_admin, %{
        title: "Orders fail when the vendor throttles",
        system_id: erp.id,
        todo: "Wait."
      })

    {:ok, _} = Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only)

    {:ok, entry} = SolvedBefore.record_use(entry, ctx.source_admin, first, true)

    {:ok, _} =
      entry
      |> Ash.Changeset.for_update(:edit, %{todo: "Call the vendor."},
        actor: ctx.source_admin,
        tenant: ctx.source.id
      )
      |> Ash.update()

    {:ok, [copy]} = SolvedBefore.list(ctx.target.id, ctx.target_admin)
    {:ok, target_alerts} = Book.list(ctx.target.id, ctx.target_admin)
    target_second = Enum.find(target_alerts, &(&1.title == second.title))
    {:ok, _} = SolvedBefore.record_use(copy, ctx.target_admin, target_second, false)

    zip = export!(ctx.source)

    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :create_only)
    assert %{updated: 0, unchanged: 1} = results.alert_entries

    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :update_existing)
    assert %{create: 0, update: 1, skip: 0} = preview.summary.alert_entries

    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    assert %{updated: 1, failed: 0} = results.alert_entries

    {:ok, [now]} = SolvedBefore.list(ctx.target.id, ctx.target_admin)
    assert now.todo == "Call the vendor."
    target_first = Enum.find(target_alerts, &(&1.title == first.title))

    assert now.uses |> Enum.map(&{&1["alert_id"], &1["helped"]}) |> Enum.sort() ==
             Enum.sort([{target_first.id, true}, {target_second.id, false}])

    {:ok, again} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    assert %{updated: 0, unchanged: 1} = again.alert_entries
  end

  # ---- The alerts' own tick ---------------------------------------------------

  test "alerts come in without the requests, and stay out when unticked", ctx do
    zip = export!(ctx.source)

    {:ok, preview} =
      Importer.validate(zip, ctx.target.id, mode: :create_only, include_alerts: false)

    refute Map.has_key?(preview.summary, :alerts)
    assert preview.summary.alert_rules.create == 3

    {:ok, results} =
      Importer.apply_import(zip, ctx.target.id, :create_only, include_alerts: false)

    refute Map.has_key?(results, :alerts)
    refute Map.has_key?(results, :alert_entries)
    assert {:ok, []} = Book.list(ctx.target.id, ctx.target_admin)

    {:ok, preview} =
      Importer.validate(zip, ctx.target.id, mode: :create_only, include_work: false)

    assert preview.summary.alerts.create == 2

    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :create_only, include_work: false)
    assert results.alerts.created == 2
  end

  # ---- Ids of the source tenant -----------------------------------------------

  describe "what a rule or an alert names by id" do
    setup ctx do
      source_pipeline =
        PipelineFactory.insert_pipeline(%{tenant_id: ctx.source.id, name: "Order sync"})

      target_pipeline =
        PipelineFactory.insert_pipeline(%{tenant_id: ctx.target.id, name: "Order sync"})

      {:ok, rule} =
        Settings.create_own_rule(ctx.source.id, ctx.source_admin, %{
          name: "Order sync fails",
          scope: :pipeline,
          ref: source_pipeline.id,
          ref_name: "Order sync (old name)",
          compare: :more,
          amount: 1,
          unit: :calls,
          answer: :"5xx",
          window: 5
        })

      {:ok, erp} = Systems.get(ctx.source.id, ctx.source_admin, "erp")

      {:ok, made_by} =
        Settings.create_own_rule(ctx.source.id, ctx.source_admin, %{
          name: "ERP calls by Order sync",
          system_id: erp.id,
          made_by: source_pipeline.id,
          compare: :more,
          amount: 1,
          unit: :calls,
          answer: :any,
          window: 5
        })

      {:ok, _alert, :new} =
        Book.raise_alert(
          ctx.source.id,
          [About.pipeline(source_pipeline.id, "Order sync"), About.system(erp)],
          SystemActor.new(),
          %{
            "title" => "Order sync fails",
            "raised_by_kind" => :watch,
            "rule" => "own:" <> rule.id
          }
        )

      %{
        source_pipeline: source_pipeline,
        target_pipeline: target_pipeline,
        rule: rule,
        made_by: made_by
      }
    end

    test "the file says the names beside the ids", ctx do
      {:ok, docs} = AlertRecords.export(ctx.source.id)

      assert %{"ref" => ref, "ref_current_name" => "Order sync"} =
               Enum.find(docs.alert_rules, &(&1["name"] == "Order sync fails"))

      assert ref == ctx.source_pipeline.id

      assert %{"made_by_name" => "Order sync"} =
               Enum.find(docs.alert_rules, &(&1["name"] == "ERP calls by Order sync"))

      assert %{"about" => [%{"kind" => "pipeline", "current_name" => "Order sync"}, _system]} =
               Enum.find(docs.alerts, &(&1["title"] == "Order sync fails"))
    end

    test "a pipeline is found by name, and an alert's own rule is the target's", ctx do
      zip = export!(ctx.source)

      {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :create_only)
      assert preview.valid, inspect(preview.errors)
      refute Enum.any?(preview.warnings, &(&1 =~ "Order sync"))

      {:ok, results} = Importer.apply_import(zip, ctx.target.id, :create_only)
      assert results.alert_rules.failed == 0, inspect(results.alert_rules)
      assert results.alert_rules.warnings == []
      assert results.alerts.warnings == []

      {:ok, own} = Settings.own_rules(ctx.target.id, ctx.target_admin)
      scoped = Enum.find(own, &(&1.name == "Order sync fails"))
      assert scoped.scope == :pipeline
      assert scoped.ref == ctx.target_pipeline.id

      assert Enum.find(own, &(&1.name == "ERP calls by Order sync")).made_by ==
               ctx.target_pipeline.id

      {:ok, alerts} = Book.list(ctx.target.id, ctx.target_admin)
      alert = Enum.find(alerts, &(&1.title == "Order sync fails"))
      assert alert.rule == "own:" <> scoped.id
      target_pipeline_id = ctx.target_pipeline.id
      assert [%{"kind" => "pipeline", "ref" => ^target_pipeline_id} | _] = alert.about

      {:ok, again} = Importer.apply_import(zip, ctx.target.id, :update_existing)
      assert again.alert_rules.updated == 0, inspect(again.alert_rules)
      assert again.alerts.unchanged == 3, inspect(again.alerts)
    end

    test "an alert finds the target's own rule when the rules are left out", ctx do
      zip = export!(ctx.source)
      {:ok, _} = Importer.apply_import(zip, ctx.target.id, :create_only, include_alerts: false)

      {:ok, results} =
        Importer.apply_import(zip, ctx.target.id, :create_only, include_alert_rules: false)

      assert results.alerts.warnings == []
      {:ok, own} = Settings.own_rules(ctx.target.id, ctx.target_admin)
      {:ok, alerts} = Book.list(ctx.target.id, ctx.target_admin)

      assert Enum.find(alerts, &(&1.title == "Order sync fails")).rule ==
               "own:" <> Enum.find(own, &(&1.name == "Order sync fails")).id
    end

    test "what the target lacks is refused or left unset, and said", ctx do
      :ok =
        ctx.target_pipeline
        |> Ash.Changeset.for_destroy(:destroy, %{}, authorize?: false, tenant: ctx.target.id)
        |> Ash.destroy()

      zip = export!(ctx.source)

      {:ok, preview} =
        Importer.validate(zip, ctx.target.id, mode: :create_only, include_pipelines: false)

      assert Enum.any?(
               preview.warnings,
               &(&1 =~ ~s(its pipeline "Order sync" is not in the tenant))
             )

      assert Enum.any?(preview.warnings, &(&1 =~ "it counts the calls any pipeline made"))
      assert Enum.any?(preview.warnings, &(&1 =~ "links to nothing"))

      {:ok, results} = Importer.apply_import(zip, ctx.target.id, :create_only)

      # A rule on a pipeline that is not here would count nothing.
      assert [refused] = results.alert_rules.errors
      assert refused =~ ~s(alert rule "Order sync fails")
      assert refused =~ "so it would count no calls"

      assert [warning] = results.alert_rules.warnings
      assert warning =~ "it counts the calls any pipeline made"

      {:ok, own} = Settings.own_rules(ctx.target.id, ctx.target_admin)
      refute Enum.find(own, &(&1.name == "Order sync fails"))
      assert Enum.find(own, &(&1.name == "ERP calls by Order sync")).made_by == nil

      {:ok, alerts} = Book.list(ctx.target.id, ctx.target_admin)
      alert = Enum.find(alerts, &(&1.title == "Order sync fails"))
      assert alert.rule == nil
      assert [%{"kind" => "pipeline", "name" => "Order sync"} | _] = alert.about
      assert Enum.any?(results.alerts.warnings, &(&1 =~ "the own rule that raised it"))
      assert Enum.any?(results.alerts.warnings, &(&1 =~ "links to nothing"))
    end

    test "a file from before the names keeps an id the tenant has", ctx do
      {:ok, docs} = AlertRecords.export(ctx.source.id)

      old =
        docs.alert_rules
        |> Enum.find(&(&1["name"] == "ERP calls by Order sync"))
        |> Map.drop(["made_by_name"])

      results = AlertRecords.apply(%{}, [], [old], [], ctx.source.id, mode: :update_existing)
      assert %{unchanged: 1, failed: 0} = results.alert_rules
    end
  end

  # ---- The people a rule also tells -------------------------------------------

  describe "the people a rule names" do
    setup ctx do
      {:ok, mia} = People.create(ctx.source.id, ctx.source_admin, %{name: "Mia Ross"})
      {:ok, sam} = People.create(ctx.source.id, ctx.source_admin, %{name: "Sam Hill"})
      {:ok, target_mia} = People.create(ctx.target.id, ctx.target_admin, %{name: "Mia Ross"})
      {:ok, target_kim} = People.create(ctx.target.id, ctx.target_admin, %{name: "Kim Lee"})

      {:ok, _} =
        Settings.set_rule(ctx.source.id, SystemActor.new(), "slow", %{
          tell: %{"also" => [mia.id, sam.id], "mail" => true}
        })

      {:ok, _} =
        Settings.set_rule(ctx.target.id, SystemActor.new(), "slow", %{
          tell: %{"also" => [target_kim.id]}
        })

      %{target_mia: target_mia, target_kim: target_kim}
    end

    defp also(tenant, actor, rule) do
      {:ok, rules} = Settings.rules(tenant.id, actor)
      Enum.find(rules, &(&1.id == rule)).tell["also"]
    end

    test "travel by name; one the target lacks is left out with a warning", ctx do
      {:ok, docs} = AlertRecords.export(ctx.source.id)

      assert %{"tell" => %{"also" => ["Mia Ross", "Sam Hill"], "mail" => true}} =
               Enum.find(docs.alert_rules, &(&1["rule"] == "slow"))

      # A rule that names nobody says so.
      assert %{"tell" => %{"also" => []}} =
               Enum.find(docs.alert_rules, &(&1["name"] == "Stock 404s"))

      zip = export!(ctx.source)

      {:ok, preview} =
        Importer.validate(zip, ctx.target.id, mode: :update_existing, include_people: false)

      assert Enum.any?(preview.warnings, &(&1 =~ ~s("Sam Hill", whom it also tells)))

      {:ok, results} =
        Importer.apply_import(zip, ctx.target.id, :update_existing, include_people: false)

      assert [warning] = results.alert_rules.warnings
      assert warning =~ ~s("Sam Hill", whom it also tells, is not among the tenant's people)
      assert also(ctx.target, ctx.target_admin, "slow") == [ctx.target_mia.id]
    end

    test "a file that does not say who is named leaves the target's", ctx do
      {:ok, docs} = AlertRecords.export(ctx.source.id)
      slow = Enum.find(docs.alert_rules, &(&1["rule"] == "slow"))

      old = Map.update!(slow, "tell", &Map.delete(&1, "also"))
      results = AlertRecords.apply(%{}, [], [old], [], ctx.target.id, mode: :update_existing)
      assert %{updated: 1, failed: 0} = results.alert_rules
      assert also(ctx.target, ctx.target_admin, "slow") == [ctx.target_kim.id]

      # Stated as empty, the list is cleared.
      none = Map.update!(slow, "tell", &Map.put(&1, "also", []))
      results = AlertRecords.apply(%{}, [], [none], [], ctx.target.id, mode: :update_existing)
      assert %{updated: 1, failed: 0} = results.alert_rules
      assert also(ctx.target, ctx.target_admin, "slow") == []
    end
  end

  # ---- Users: members of the target only --------------------------------------

  test "who has an alert is a member of the target, or nobody, with a warning", ctx do
    # A user of the installation who is no member of the target.
    outsider = admin(ctx.source)
    {:ok, alerts} = Book.list(ctx.source.id, ctx.source_admin)
    slow = Enum.find(alerts, &(&1.title == "Slow answers"))
    {:ok, _} = Book.take(slow, ctx.source_admin, outsider)

    zip = export!(ctx.source)

    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :create_only)
    assert [warning] = Enum.filter(preview.warnings, &(&1 =~ "is not a member of the tenant"))
    assert warning =~ "Slow answers"
    assert warning =~ to_string(outsider.email)

    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :create_only)
    assert [warning] = results.alerts.warnings
    assert warning =~ "who has it, #{outsider.email}, is not a member of the tenant"

    {:ok, alerts} = Book.list(ctx.target.id, ctx.target_admin)
    assert Enum.find(alerts, &(&1.title == "Slow answers")).holder_id == nil
    assert Enum.find(alerts, &(&1.title == "Orders fail")).holder_id == ctx.source_admin.id
  end

  # ---- The newer of the two wins ----------------------------------------------

  test "an older file does not reopen an ended alert, and brings only what it lacks", ctx do
    {:ok, _} = Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only)
    {:ok, docs} = AlertRecords.export(ctx.source.id)
    old = Enum.find(docs.alerts, &(&1["title"] == "Orders fail"))
    assert old["state"] == "open"

    {:ok, alerts} = Book.list(ctx.target.id, ctx.target_admin)
    copy = Enum.find(alerts, &(&1.title == "Orders fail"))
    {:ok, _} = Book.end_alert(copy, ctx.target_admin, "Fixed here.")
    {:ok, ended} = Book.get(ctx.target.id, ctx.target_admin, copy.id)
    opts = [mode: :update_existing]

    # The file adds nothing: the preview and the import both say unchanged.
    {summary, [], _warnings} = AlertRecords.preview([old], [], [], ctx.target.id, %{}, opts)
    assert %{create: 0, update: 0, skip: 1} = summary.alerts
    results = AlertRecords.apply(%{}, [old], [], [], ctx.target.id, opts)
    assert %{updated: 0, unchanged: 1, failed: 0} = results.alerts

    # With an event and someone told the target lacks, only those come.
    note = %{"kind" => "note", "text" => "Seen on the source.", "at" => old["last_seen_at"]}
    told = %{"name" => "Mia Ross", "how" => "Mail"}

    more =
      old
      |> Map.update!("events", &(&1 ++ [note]))
      |> Map.merge(%{"summary" => "Older words.", "told" => [told], "closes_when" => "Never"})
      |> Map.drop(["holder"])

    {summary, [_change], _warnings} =
      AlertRecords.preview([more], [], [], ctx.target.id, %{}, opts)

    assert %{create: 0, update: 1, skip: 0} = summary.alerts
    results = AlertRecords.apply(%{}, [more], [], [], ctx.target.id, mode: :overwrite_all)
    assert %{updated: 1, failed: 0} = results.alerts

    {:ok, now} = Book.get(ctx.target.id, ctx.target_admin, copy.id)
    assert now.state == :over
    assert now.ended_how == "Fixed here."
    assert now.ended_at == ended.ended_at
    assert now.last_seen_at == ended.last_seen_at
    assert now.summary == "Half the calls are refused."
    assert now.closes_when == ended.closes_when
    assert now.holder_id == ctx.source_admin.id
    assert told in now.told
    assert "Seen on the source." in Enum.map(now.events, & &1.text)

    results = AlertRecords.apply(%{}, [more], [], [], ctx.target.id, opts)
    assert %{updated: 0, unchanged: 1} = results.alerts
  end

  test "an older file does not un-check a Solved before entry", ctx do
    {:ok, erp} = Systems.get(ctx.source.id, ctx.source_admin, "erp")

    {:ok, _} =
      SolvedBefore.write(ctx.source.id, ctx.source_admin, %{
        title: "The vendor throttles",
        system_id: erp.id,
        todo: "Wait."
      })

    {:ok, %{alert_entries: [old]}} = AlertRecords.export(ctx.source.id)
    assert old["state"] == "draft"
    results = AlertRecords.apply(%{}, [], [], [old], ctx.target.id)
    assert results.alert_entries.created == 1, inspect(results.alert_entries)

    {:ok, [copy]} = SolvedBefore.list(ctx.target.id, ctx.target_admin)
    {:ok, copy} = SolvedBefore.edit(copy, ctx.target_admin, %{todo: "Call the vendor."})
    {:ok, checked} = SolvedBefore.publish(copy, ctx.target_admin)
    opts = [mode: :update_existing]

    {summary, [], _warnings} = AlertRecords.preview([], [], [old], ctx.target.id, %{}, opts)
    assert %{create: 0, update: 0, skip: 1} = summary.alert_entries
    results = AlertRecords.apply(%{}, [], [], [old], ctx.target.id, opts)
    assert %{updated: 0, unchanged: 1, failed: 0} = results.alert_entries

    # What the file has that the entry lacks is still added.
    line = %{"at" => "2020-01-01T00:00:00Z", "text" => "Seen before.", "how" => "By hand"}
    more = old |> Map.update!("history", &(&1 ++ [line])) |> Map.put("todo", "Older words.")

    {summary, [_change], _warnings} =
      AlertRecords.preview([], [], [more], ctx.target.id, %{}, opts)

    assert %{update: 1} = summary.alert_entries
    results = AlertRecords.apply(%{}, [], [], [more], ctx.target.id, opts)
    assert %{updated: 1, failed: 0} = results.alert_entries

    {:ok, [now]} = SolvedBefore.list(ctx.target.id, ctx.target_admin)
    assert now.state == :published
    assert now.checked_at == checked.checked_at
    assert now.checked_by_id == ctx.target_admin.id
    assert now.todo == "Call the vendor."
    assert line in now.history
    assert length(now.history) == length(checked.history) + 1
  end

  test "an entry the tenant has keeps its system and where it shows", ctx do
    {:ok, erp} = Systems.get(ctx.source.id, ctx.source_admin, "erp")

    {:ok, entry} =
      SolvedBefore.write(ctx.source.id, ctx.source_admin, %{
        title: "The vendor throttles",
        system_id: erp.id,
        todo: "Wait.",
        state: :published,
        shows_on: ["k"]
      })

    {:ok, %{alert_entries: [doc]}} = AlertRecords.export(ctx.source.id)
    opts = [mode: :update_existing]

    # A system the tenant lacks: said, and the entry's own stays.
    lost = Map.merge(doc, %{"system" => "gone", "todo" => "Wait longer."})
    results = AlertRecords.apply(%{}, [], [], [lost], ctx.source.id, opts)
    assert %{updated: 1, failed: 0} = results.alert_entries
    assert [warning] = results.alert_entries.warnings
    assert warning =~ "its system gone is neither here nor in the file; it keeps the system"

    # No system and no `shows_on` in the file: both stay.
    bare = doc |> Map.drop(["system", "shows_on"]) |> Map.put("todo", "Wait a day.")
    results = AlertRecords.apply(%{}, [], [], [bare], ctx.source.id, opts)
    assert %{updated: 1, failed: 0} = results.alert_entries
    assert results.alert_entries.warnings == []

    {:ok, now} = SolvedBefore.get(ctx.source.id, ctx.source_admin, entry.id)
    assert now.todo == "Wait a day."
    assert now.system_id == erp.id
    assert now.shows_on == ["k"]

    # Stated, where it shows is the file's.
    stated = Map.put(bare, "shows_on", ["other"])
    results = AlertRecords.apply(%{}, [], [], [stated], ctx.source.id, opts)
    assert %{updated: 1} = results.alert_entries
    {:ok, now} = SolvedBefore.get(ctx.source.id, ctx.source_admin, entry.id)
    assert now.shows_on == ["other"]
  end

  # ---- Files edited by hand ---------------------------------------------------

  test "a file edited into nonsense is refused with a reason, never raised on", ctx do
    rules = [
      %{"rule" => "slow", "systems" => ["erp"]},
      %{"rule" => "slow", "systems" => "erp"},
      %{"rule" => "slow", "settings" => "x"},
      %{"rule" => "slow", "settings" => %{"times" => %{"a" => 1}}},
      %{"rule" => "slow", "systems" => [%{"system" => "erp", "settings" => "x"}]},
      %{"rule" => "own:" <> Ecto.UUID.generate(), "name" => "Bogus", "scope" => "bogus_scope"},
      %{"rule" => "own:" <> Ecto.UUID.generate(), "name" => "Null", "scope" => nil},
      "x"
    ]

    for mode <- [:create_only, :update_existing] do
      {summary, [], warnings} =
        AlertRecords.preview(["x"], rules, [7], ctx.target.id, %{}, mode: mode)

      assert %{create: 0, update: 0, skip: 8} = summary.alert_rules
      assert %{create: 0, update: 0, skip: 1} = summary.alerts
      assert %{create: 0, update: 0, skip: 1} = summary.alert_entries

      results = AlertRecords.apply(%{}, ["x"], rules, [7], ctx.target.id, mode: mode)
      assert %{created: 0, updated: 0, failed: 8} = results.alert_rules
      assert %{failed: 1, errors: ["an alert of the file: it is not a document"]} = results.alerts

      assert %{failed: 1, errors: ["a Solved before entry of the file: it is not a document"]} =
               results.alert_entries

      # The preview says what the import then refuses.
      for error <- results.alert_rules.errors, do: assert(error in warnings)
      errors = Enum.join(results.alert_rules.errors, "\n")
      assert errors =~ ~s(alert rule "slow": a place where it differs names neither a system)
      assert errors =~ ~s(alert rule "slow": its systems are not a list)
      assert errors =~ ~s(alert rule "slow": its settings are not a map)
      assert errors =~ ~s(alert rule "slow": Times)
      assert errors =~ ~s(alert rule "slow": the settings of a place where it differs)
      assert errors =~ ~s(alert rule "Bogus": its scope "bogus_scope" is none of all, system)
      assert errors =~ ~s(alert rule "Null": its scope nil is none of)
      assert errors =~ "an alert rule of the file: it is not a document"
    end

    assert [] = Ash.read!(WatchRule, tenant: ctx.target.id, authorize?: false)
    assert {:ok, []} = Settings.own_rules(ctx.target.id, ctx.target_admin)
  end

  test "a watched rule and its systems are written together or not at all", ctx do
    rule = %{
      "rule" => "failing",
      "enabled" => false,
      "systems" => [
        %{"system" => "erp", "note" => "Fine"},
        # Passes the plan and fails at the write: a note is 300 characters at most.
        %{"host" => "old.example.com", "note" => String.duplicate("n", 301)}
      ]
    }

    results = AlertRecords.apply(%{}, [], [rule], [], ctx.target.id, mode: :update_existing)
    assert %{created: 0, failed: 1, errors: [_]} = results.alert_rules
    assert [] = Ash.read!(WatchRule, tenant: ctx.target.id, authorize?: false)
    assert [] = Ash.read!(WatchRuleSystem, tenant: ctx.target.id, authorize?: false)
  end

  test "a rule on a system or an environment the target lacks is refused in the preview too",
       ctx do
    own = fn name, more ->
      Map.merge(
        %{
          "rule" => "own:" <> Ecto.UUID.generate(),
          "name" => name,
          "compare" => "more",
          "amount" => 1,
          "unit" => "calls",
          "answer" => "any",
          "window" => 5
        },
        more
      )
    end

    rules = [
      own.("On a lost system", %{"scope" => "system", "system" => "nope"}),
      own.("In a lost environment", %{"scope" => "all", "environment" => "Staging"}),
      %{"rule" => "failing", "enabled" => false, "systems" => [%{"system" => "nope"}]}
    ]

    opts = [mode: :update_existing]

    {summary, [], warnings} =
      AlertRecords.preview([], rules, [], ctx.target.id, %{environments: []}, opts)

    assert %{create: 0, update: 0, skip: 3} = summary.alert_rules

    results = AlertRecords.apply(%{}, [], rules, [], ctx.target.id, opts)
    assert %{created: 0, failed: 3} = results.alert_rules
    assert Enum.sort(results.alert_rules.errors) == Enum.sort(warnings)

    assert Enum.sort(warnings) == [
             ~s(alert rule "In a lost environment": the environment "Staging" is not in the tenant),
             ~s(alert rule "On a lost system": the system "nope" is not in the tenant),
             ~s(alert rule "failing": the system "nope" is not in the tenant)
           ]

    assert [] = Ash.read!(WatchRule, tenant: ctx.target.id, authorize?: false)

    # An environment the file is about to create counts as found.
    {summary, _changes, []} =
      AlertRecords.preview(
        [],
        [Enum.at(rules, 1)],
        [],
        ctx.target.id,
        %{environments: ["Staging"]},
        opts
      )

    assert %{create: 1} = summary.alert_rules
  end

  test "importing the same file twice changes nothing the second time", ctx do
    {:ok, source_erp} = Systems.get(ctx.source.id, ctx.source_admin, "erp")
    {:ok, erp} = Systems.get(ctx.target.id, ctx.target_admin, "erp")

    {:ok, _} =
      SolvedBefore.write(ctx.source.id, ctx.source_admin, %{
        title: "The vendor throttles",
        system_id: source_erp.id,
        todo: "Wait."
      })

    # The target's rules say more than the file's: a text and a time the
    # file has none of, and a host the file does not list.
    {:ok, _} =
      Settings.create_own_rule(ctx.target.id, ctx.target_admin, %{
        name: "Stock 404s",
        system_id: erp.id,
        conditions: [%{"type" => "method", "operator" => "equals", "pattern" => "GET"}],
        compare: :more,
        amount: 99,
        unit: :calls,
        answer: :slower,
        slower_ms: 900,
        text: "Stock is slow",
        quiet_from: "22:00",
        quiet_to: "06:00",
        window: 10
      })

    {:ok, _} =
      Settings.set_rule_system(
        ctx.target.id,
        SystemActor.new(),
        "failing",
        "host:old.example.com",
        %{watched: false, note: "Retired"}
      )

    zip = export!(ctx.source)

    {:ok, first} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    assert %{created: 1, updated: 2, failed: 0} = first.alert_rules
    assert %{created: 2, failed: 0} = first.alerts
    assert %{created: 1, failed: 0} = first.alert_entries

    {:ok, [own]} = Settings.own_rules(ctx.target.id, ctx.target_admin)

    assert %{amount: 3, answer: :status, status: 404, slower_ms: nil, text: nil, enabled: false} =
             own

    assert %{quiet_from: nil, quiet_to: nil} = own
    assert [%{"type" => "path"}] = own.conditions

    {:ok, rules} = Settings.rules(ctx.target.id, ctx.target_admin)
    assert %{systems: [%{system_name: "ERP"}]} = Enum.find(rules, &(&1.id == "failing"))

    for mode <- [:update_existing, :overwrite_all] do
      {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: mode)
      assert %{create: 0, update: 0, skip: 3} = preview.summary.alert_rules
      assert %{create: 0, update: 0, skip: 2} = preview.summary.alerts
      assert %{create: 0, update: 0, skip: 1} = preview.summary.alert_entries

      {:ok, again} = Importer.apply_import(zip, ctx.target.id, mode)
      assert %{created: 0, updated: 0, unchanged: 3, failed: 0} = again.alert_rules
      assert %{created: 0, updated: 0, unchanged: 2, failed: 0} = again.alerts
      assert %{created: 0, updated: 0, unchanged: 1, failed: 0} = again.alert_entries
    end
  end

  test "a watched rule's systems are left alone by a file that does not state them", ctx do
    {:ok, _} =
      Settings.set_rule_system(
        ctx.target.id,
        SystemActor.new(),
        "failing",
        "host:old.example.com",
        %{watched: false}
      )

    results =
      AlertRecords.apply(%{}, [], [%{"rule" => "failing", "enabled" => false}], [], ctx.target.id,
        mode: :update_existing
      )

    assert %{updated: 1, failed: 0} = results.alert_rules

    assert [%{host: "old.example.com"}] =
             Ash.read!(WatchRuleSystem, tenant: ctx.target.id, authorize?: false)

    # Stated as empty, they are removed.
    stated = %{"rule" => "failing", "enabled" => false, "systems" => []}
    results = AlertRecords.apply(%{}, [], [stated], [], ctx.target.id, mode: :update_existing)
    assert %{updated: 1, failed: 0} = results.alert_rules
    assert [] = Ash.read!(WatchRuleSystem, tenant: ctx.target.id, authorize?: false)
  end

  # ---- Uses and events that name nothing --------------------------------------

  test "a use that says no alert is kept, and one of an alert that is not here left out", ctx do
    {:ok, erp} = Systems.get(ctx.target.id, ctx.target_admin, "erp")

    {:ok, here, :new} =
      Book.raise_alert(ctx.target.id, [About.system(erp)], SystemActor.new(), %{
        "title" => "Already here",
        "raised_by_kind" => :person
      })

    refused = %{
      "id" => Ecto.UUID.generate(),
      "title" => "Lost",
      "about" => [%{"kind" => "system", "key" => "gone"}]
    }

    bare = %{"helped" => true, "who" => "Someone"}

    entry = %{
      "id" => Ecto.UUID.generate(),
      "title" => "Restart it",
      "system" => "erp",
      "state" => "draft",
      "uses" => [
        bare,
        %{"alert_id" => refused["id"], "helped" => false},
        %{"alert_id" => Ecto.UUID.generate(), "helped" => false}
      ]
    }

    {_summary, _changes, warnings} =
      AlertRecords.preview([refused], [], [entry], ctx.target.id, %{})

    left_out =
      ~s(Solved before entry "Restart it": 2 of its uses name an alert that is not in the tenant; left out)

    assert left_out in warnings

    results = AlertRecords.apply(%{}, [refused], [], [entry], ctx.target.id)
    assert %{created: 1, failed: 0, warnings: [^left_out]} = results.alert_entries
    {:ok, [stored]} = SolvedBefore.list(ctx.target.id, ctx.target_admin)
    assert stored.uses == [bare]

    # A use of an alert added by a later file does not drop the one that
    # says no alert, and neither is added twice.
    use = %{"alert_id" => here.id, "helped" => true}
    more = Map.put(entry, "uses", [bare, use])
    opts = [mode: :update_existing]

    results = AlertRecords.apply(%{}, [], [], [more], ctx.target.id, opts)
    assert %{updated: 1, failed: 0, warnings: []} = results.alert_entries
    {:ok, [stored]} = SolvedBefore.list(ctx.target.id, ctx.target_admin)
    assert stored.uses == [bare, use]

    results = AlertRecords.apply(%{}, [], [], [more], ctx.target.id, opts)
    assert %{updated: 0, unchanged: 1} = results.alert_entries
  end

  test "an event without a time that can be read is left out, with a warning", ctx do
    {:ok, docs} = AlertRecords.export(ctx.source.id)

    doc =
      docs.alerts
      |> Enum.find(&(&1["title"] == "Orders fail"))
      |> Map.update!(
        "events",
        &(&1 ++ [%{"kind" => "note", "text" => "When?", "at" => "yesterday"}, "x"])
      )

    left_out =
      ~s(alert ALR-1 "Orders fail": 2 of its events say no time that can be read; left out)

    {_summary, _changes, warnings} = AlertRecords.preview([doc], [], [], ctx.target.id, %{})
    assert left_out in warnings

    results = AlertRecords.apply(%{}, [doc], [], [], ctx.target.id)
    assert %{created: 1, failed: 0, warnings: [^left_out]} = results.alerts

    {:ok, [alert]} = Book.list(ctx.target.id, ctx.target_admin)
    {:ok, alert} = Book.get(ctx.target.id, ctx.target_admin, alert.id)
    assert Enum.map(alert.events, & &1.kind) == [:raised, :taken, :note]

    # It is not added by the next import either.
    results = AlertRecords.apply(%{}, [doc], [], [], ctx.target.id, mode: :update_existing)
    assert %{updated: 0, unchanged: 1, warnings: [^left_out]} = results.alerts
    {:ok, alert} = Book.get(ctx.target.id, ctx.target_admin, alert.id)
    assert length(alert.events) == 3
  end
end
