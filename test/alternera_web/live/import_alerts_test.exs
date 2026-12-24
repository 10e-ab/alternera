defmodule AlterneraWeb.ImportAlertsTest do
  @moduledoc """
  The import page with a file that carries alerts and alert rules: an
  Include tick for the alerts with the Solved before entries and one for
  the alert rules, apart from Requests and tasks; their rows in the
  preview follow their ticks, and so does the import. The rules are a
  tenant admin's: for another member the preview says so and counts them
  skipped.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Alerts.{About, Book, Settings}
  alias Alternera.ExportImport.{AlertRecords, Archive}
  alias Alternera.Landscape.Systems
  alias Alternera.MaskingFixtures
  alias Alternera.SystemActor

  setup do
    source = create_tenant()
    target = create_tenant()
    admin = MaskingFixtures.member(source, "tenant_admin")
    target_admin = MaskingFixtures.member(target, "tenant_admin")

    {:ok, erp} = Systems.create(source.id, admin, %{key: "erp", name: "ERP"})
    {:ok, _} = Systems.create(target.id, target_admin, %{key: "erp", name: "ERP"})

    {:ok, _alert, :new} =
      Book.raise_alert(source.id, [About.system(erp)], SystemActor.new(), %{
        "title" => "Orders fail",
        "raised_by_kind" => :person
      })

    {:ok, _} = Settings.set_rule(source.id, SystemActor.new(), "slow", %{enabled: false})

    {:ok, records} = AlertRecords.export(source.id)
    {:ok, zip} = Archive.create_archive([], [], source, intake_records: records)

    {:ok, target: target, target_admin: target_admin, zip: zip}
  end

  defp preview(conn, user, zip) do
    conn = log_in_user(conn, user)
    {:ok, view, _html} = live(conn, "/import")

    view
    |> file_input("#import-upload-form", :import_file, [
      %{name: "export.zip", content: zip, type: "application/zip"}
    ])
    |> render_upload("export.zip")

    view |> element("#import-upload-form") |> render_submit()
    view
  end

  defp slow(ctx) do
    {:ok, rules} = Settings.rules(ctx.target.id, ctx.target_admin)
    Enum.find(rules, &(&1.id == "slow"))
  end

  test "the alerts and the alert rules each have a tick and a row", %{conn: conn} = ctx do
    view = preview(conn, ctx.target_admin, ctx.zip)

    assert has_element?(view, "#import-include-alerts[checked]")
    assert has_element?(view, "label", "Alerts and Solved before")
    assert has_element?(view, "#import-include-alert_rules[checked]")
    assert has_element?(view, "label", "Alert rules")
    # The file carries no requests: no tick for them.
    refute has_element?(view, "#import-include-work")

    assert has_element?(view, "#import-work-alerts td[data-count='create']", "1")
    assert has_element?(view, "#import-work-alert_rules td[data-count='create']", "1")

    view |> element("button[phx-click='apply_import']") |> render_click()

    assert has_element?(view, "#import-results-alerts", "Created: 1")
    assert has_element?(view, "#import-results-alert_rules", "Created: 1")
    assert {:ok, [%{title: "Orders fail"}]} = Book.list(ctx.target.id, ctx.target_admin)
    assert slow(ctx).enabled == false
  end

  test "unticking Alerts and Solved before leaves the alerts out, not the rules",
       %{conn: conn} = ctx do
    view = preview(conn, ctx.target_admin, ctx.zip)

    view |> element("#import-include-alerts") |> render_click()

    assert has_element?(view, "#import-include-alerts:not([checked])")
    refute has_element?(view, "#import-work-alerts")
    assert has_element?(view, "#import-work-alert_rules td[data-count='create']", "1")

    view |> element("button[phx-click='apply_import']") |> render_click()

    refute has_element?(view, "#import-results-alerts")
    assert has_element?(view, "#import-results-alert_rules", "Created: 1")
    assert {:ok, []} = Book.list(ctx.target.id, ctx.target_admin)
  end

  test "unticking Alert rules leaves the rules out, not the alerts", %{conn: conn} = ctx do
    view = preview(conn, ctx.target_admin, ctx.zip)

    view |> element("#import-include-alert_rules") |> render_click()

    assert has_element?(view, "#import-include-alert_rules:not([checked])")
    refute has_element?(view, "#import-work-alert_rules")
    assert has_element?(view, "#import-work-alerts td[data-count='create']", "1")

    view |> element("button[phx-click='apply_import']") |> render_click()

    refute has_element?(view, "#import-results-alert_rules")
    assert has_element?(view, "#import-results-alerts", "Created: 1")
    assert slow(ctx).enabled == true
  end

  test "a member who is no tenant admin is told the rules are skipped", %{conn: conn} = ctx do
    view = preview(conn, MaskingFixtures.member(ctx.target, "test_admin"), ctx.zip)

    assert has_element?(view, "#import-preview-warnings", "needs the tenant admin role")
    assert has_element?(view, "#import-work-alert_rules td[data-count='create']", "0")
    assert has_element?(view, "#import-work-alert_rules td[data-count='skip']", "1")

    view |> element("button[phx-click='apply_import']") |> render_click()

    assert has_element?(view, "#import-results-alert_rules", "Skipped: 1")
    assert has_element?(view, "#import-results-alert_rules-warnings", "tenant admin role")
    assert has_element?(view, "#import-results-alerts", "Created: 1")
    assert slow(ctx).enabled == true
  end
end
