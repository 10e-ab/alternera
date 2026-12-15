defmodule Alternera.ExportImport.AlertImportTest do
  @moduledoc """
  Alerts travel with the requests and the watched rules' settings with
  every Export all (format version 25, plan 072 phase 6): an alert lands on
  the target's system with its number, its timeline and who has it; a
  rule's setting is written over the target's; an import run twice leaves
  the alerts; one whose system is nowhere is refused, not the import. The
  Solved before entries travel with the alerts: sections, state, uses and
  system, the uses pointing at the alerts as imported.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Alerts.{About, Book, Settings, SolvedBefore}
  alias Alternera.ExportImport.{AlertRecords, Archive, Importer, TenantResources}
  alias Alternera.Landscape.Systems
  alias Alternera.SystemActor
  alias Alternera.TestHelpers

  setup do
    source = TestHelpers.create_tenant()
    target = TestHelpers.create_tenant()
    source_admin = admin(source)
    target_admin = admin(target)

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
end
