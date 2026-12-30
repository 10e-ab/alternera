defmodule AlterneraWeb.AlertRulesLiveTest do
  @moduledoc """
  Rules (`/alerts/rules`): the watched rules with their
  sentences; a rule opened, its numbers changed with a preview from the
  counted history, saved and put back; a system or an unnamed host that
  differs; own rules on a system or a host, written, previewed against the
  recorded calls, saved, switched off and deleted; and a member who reads
  but cannot change.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.ListFixtures

  alias Alternera.Alerts.Settings
  alias Alternera.Landscape.Systems

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})

    {:ok, erp} =
      Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"}, [
        %{host_pattern: "api.erp.example"}
      ])

    %{conn: log_in_user(conn, admin), tenant: tenant, admin: admin, erp: erp}
  end

  defp rule(ctx, id) do
    {:ok, rules} = Settings.rules(ctx.tenant.id, ctx.admin)
    Enum.find(rules, &(&1.id == id))
  end

  test "a watched rule opens, previews, saves its numbers and goes back", ctx do
    {:ok, view, _html} = live(ctx.conn, "/alerts/rules")
    assert has_element?(view, "#rule-failing")
    assert view |> element("#rule-certificate") |> render() =~ "Not watched yet"

    view |> element("#rule-failing") |> render_click()
    assert has_element?(view, "#rule-form-failing")
    assert render_async(view) =~ "Would have raised in the last 30 days"

    view
    |> form("#rule-form-failing", %{"rule" => %{"share" => "35"}})
    |> render_change()

    assert view |> element("#rule-detail-failing") |> render() =~ "Changed: share, from 20 to 35"

    view |> element("#urgency-failing button[phx-value-urgency=normal]") |> render_click()
    view |> form("#rule-form-failing") |> render_submit()

    assert %{numbers: %{"share" => 35}, urgency: :normal} = rule(ctx, "failing")

    view |> element("#rule-reset-failing") |> render_click()
    assert %{numbers: %{"share" => 20}, changed: []} = rule(ctx, "failing")

    view |> element("#rule-switch-quiet") |> render_click()
    assert %{enabled: false} = rule(ctx, "quiet")
  end

  test "the rule for uninspected HTTPS holds all its numbers and is of low urgency", ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/alerts/rules")
    view |> element("#rule-not_inspected") |> render_click()

    for key <- ~w(count window over_after),
        do: assert(has_element?(view, "#rule-sentence-not_inspected input[name='rule[#{key}]']"))

    assert view |> element("#rule-not_inspected") |> render() =~ "at least 1 HTTPS connection"
    assert view |> element("#rule-not_inspected") |> render() =~ "Low"
  end

  test "a system differs from the rest and goes back to the same", ctx do
    {:ok, view, _html} = live(ctx.conn, "/alerts/rules")
    view |> element("#rule-failing") |> render_click()

    view |> form("#differ-add-failing", %{"place" => ctx.erp.id}) |> render_change()
    assert has_element?(view, "#differ-failing-#{ctx.erp.id}")

    view
    |> form("#differ-form-failing-#{ctx.erp.id}", %{
      "settings" => %{"share" => "60"},
      "note" => "Fails a share on purpose"
    })
    |> render_submit()

    assert %{systems: [%{numbers: %{"share" => 60}, note: "Fails a share on purpose"}]} =
             rule(ctx, "failing")

    assert view |> element("#rule-failing") |> render() =~ "ERP"

    view |> element("#differ-same-failing-#{ctx.erp.id}") |> render_click()
    assert %{systems: []} = rule(ctx, "failing")
  end

  # A minute of calls to a host no system has, as the live count writes it.
  defp seen_host(ctx, host) do
    Alternera.Repo.query!(
      "INSERT INTO alert_call_minutes (tenant_id, host, minute, node, calls) VALUES ($1, $2, $3, 'test', 4)",
      [
        Ecto.UUID.dump!(ctx.tenant.id),
        host,
        NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)
      ]
    )
  end

  test "a host nobody named can differ, as a system can", ctx do
    seen_host(ctx, "cdn.fonts.example")
    {:ok, view, _html} = live(ctx.conn, "/alerts/rules")
    assert has_element?(view, "#alert-rules-page h1", "Rules")
    view |> element("#rule-failing") |> render_click()

    view |> form("#differ-add-failing", %{"place" => "host:cdn.fonts.example"}) |> render_change()
    row = view |> element("#differ-failing-host-cdn-fonts-example") |> render()
    assert row =~ "cdn.fonts.example"
    assert row =~ "host, not named"

    assert %{systems: [%{host: "cdn.fonts.example", place: "host:cdn.fonts.example"}]} =
             rule(ctx, "failing")

    view |> element("#differ-same-failing-host-cdn-fonts-example") |> render_click()
    assert %{systems: []} = rule(ctx, "failing")
  end

  test "an own rule on calls to a host says what the alert is about", ctx do
    seen_host(ctx, "cdn.fonts.example")
    {:ok, view, _html} = live(ctx.conn, "/alerts/rules")
    view |> element("#alert-rules-new") |> render_click()
    assert view |> element("#own-about-new") |> render() =~ "each system or host the calls go to"

    view
    |> form("#own-form-new", %{
      "rule" => %{
        "name" => "Fonts fail",
        "to" => "host:cdn.fonts.example",
        "compare" => "more",
        "amount" => "2",
        "unit" => "calls",
        "answer" => "5xx",
        "window" => "10"
      }
    })
    |> render_change()

    assert view |> element("#own-about-new") |> render() =~ "the admins are told"

    view |> form("#own-form-new") |> render_submit()

    {:ok, [own]} = Settings.own_rules(ctx.tenant.id, ctx.admin)
    assert %{scope: :host, ref: "cdn.fonts.example", system_id: nil} = own
    assert view |> element("#own-#{own.id}") |> render() =~ "cdn.fonts.example (host, not named)"
  end

  test "a pipeline with a Raise an alert step is listed with what its alerts are about", ctx do
    step = %{
      "id" => "alert",
      "plugin" => "raise_alert",
      "settings" => %{"title" => "Orders are stuck", "also_about" => "erp"}
    }

    Alternera.PipelineFactory.insert_pipeline(%{
      tenant_id: ctx.tenant.id,
      name: "orders-to-erp",
      before: [step]
    })

    {:ok, view, _html} = live(ctx.conn, "/alerts/rules")
    table = view |> element("#alert-rules-pipelines") |> render()
    assert table =~ "orders-to-erp"
    assert table =~ "Orders are stuck"
    assert table =~ "pipeline"
    assert table =~ "Also about erp"
  end

  test "an own rule is written with a preview, saved, switched off and deleted", ctx do
    for _ <- 1..3,
        do:
          create_http_exchange(ctx.tenant, %{
            url: "https://api.erp.example/api/stock/1",
            status_code: 404
          })

    {:ok, view, _html} = live(ctx.conn, "/alerts/rules")
    assert has_element?(view, "#alert-rules-own-empty")

    view |> element("#alert-rules-new") |> render_click()
    assert has_element?(view, "#own-form-new")

    view
    |> form("#own-form-new", %{
      "rule" => %{
        "name" => "Stock 404s",
        "to" => "system:" <> ctx.erp.id,
        "compare" => "more",
        "amount" => "2",
        "unit" => "calls",
        "answer" => "status",
        "window" => "10"
      }
    })
    |> render_change()

    view |> element("#own-add-condition-new") |> render_change(%{"condition_type" => "path"})
    assert has_element?(view, "#own-condition-new-0")

    render_hook(view, "update_condition", %{
      "key" => "0",
      "field" => "pattern",
      "value" => "/api/stock"
    })

    render_hook(view, "update_condition_operator", %{"operator_0" => "starts_with"})

    view |> form("#own-form-new", %{"rule" => %{"status" => "404"}}) |> render_change()
    assert render_async(view) =~ "1 time"

    view |> form("#own-form-new") |> render_submit()

    {:ok, [own]} = Settings.own_rules(ctx.tenant.id, ctx.admin)
    assert %{name: "Stock 404s", status: 404, system_id: system_id} = own

    assert [%{"type" => "path", "operator" => "starts_with", "pattern" => "/api/stock"}] =
             own.conditions

    assert system_id == ctx.erp.id
    assert own.scope == :system
    assert has_element?(view, "#own-#{own.id}")
    # Written in the rule form's words, not the stored operator.
    assert has_element?(view, "#own-calls-#{own.id}", "Path Pattern starts with /api/stock")

    view |> element("#own-switch-#{own.id}") |> render_click()
    {:ok, [own]} = Settings.own_rules(ctx.tenant.id, ctx.admin)
    refute own.enabled

    view |> element("#own-#{own.id}") |> render_click()
    view |> element("#own-delete-#{own.id}") |> render_click()
    assert {:ok, []} = Settings.own_rules(ctx.tenant.id, ctx.admin)
  end

  test "an own rule that is not whole is not saved", ctx do
    {:ok, view, _html} = live(ctx.conn, "/alerts/rules")
    view |> element("#alert-rules-new") |> render_click()

    html =
      view
      |> form("#own-form-new", %{"rule" => %{"name" => "Too many", "answer" => "status"}})
      |> render_submit()

    assert html =~ "Not saved" or html =~ "status"
    assert {:ok, []} = Settings.own_rules(ctx.tenant.id, ctx.admin)
  end

  test "a member reads what raises alerts but cannot change it", ctx do
    viewer = create_user(%{})
    create_membership(viewer, ctx.tenant, "log_viewer")

    viewer =
      Ash.update!(viewer, %{current_tenant_id: ctx.tenant.id},
        action: :set_current_tenant,
        authorize?: false
      )

    conn = log_in_user(build_conn(), viewer)

    {:ok, view, _html} = live(conn, "/alerts/rules")
    assert has_element?(view, "#rule-failing")
    refute has_element?(view, "#alert-rules-new")
    assert has_element?(view, "#rule-switch-failing[disabled]")

    view |> element("#rule-failing") |> render_click()
    refute has_element?(view, "#rule-save-failing")
  end
end
