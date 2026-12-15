defmodule AlterneraWeb.ReleaseAlertRulesTest do
  @moduledoc """
  Alert rules and a release, on the screens: a rule watches one environment
  (Configure alerts' Watches column and "Watches traffic in", Copy to… a
  rule of its own in another one); a ready release that moves a step a rule
  watches says "Touches 1 alert rule", Activate… opens the rules under the
  list, Also watch changes the rule at once, the button reads "Activate
  anyway" until it is looked after, and afterwards a callout names a rule
  that matches no call; the comparison lists the rule and marks the step.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Alerts.Settings
  alias Alternera.Landscape.Systems
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Releases
  alias Alternera.Testing.Environment

  defp request(client, path) do
    %{
      "id" => "erp",
      "plugin" => "request",
      "settings" => %{
        "method" => "POST",
        "url" => "https://api.erp.example" <> path,
        "as_client_id" => client.id
      }
    }
  end

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id, timezone: "UTC"})
    client = create_client(tenant, %{pipelines_may_act_as: true})

    {:ok, erp} =
      Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"}, [
        %{host_pattern: "api.erp.example"}
      ])

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "orders-to-erp",
          host_pattern: "shop.example",
          priority: 100,
          before: [request(client, "/salesorders")],
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        tenant: tenant.id,
        actor: admin
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, rule} =
      Settings.create_own_rule(tenant.id, admin, %{
        name: "Orders are slow into the ERP",
        scope: :system,
        system_id: erp.id,
        made_by: pipeline.id,
        conditions: [
          %{"type" => "path", "operator" => "equals", "pattern" => "/salesorders"},
          %{"type" => "method", "value" => ["POST"]}
        ],
        compare: :more,
        amount: 10,
        answer: :slower,
        slower_ms: 4000,
        window: 15
      })

    %{
      conn: log_in_user(conn, admin),
      tenant: tenant,
      admin: admin,
      client: client,
      erp: erp,
      pipeline: pipeline,
      rule: rule
    }
  end

  defp release_moving_the_step(ctx) do
    {:ok, tenant} = Releases.turn_on(ctx.tenant, ctx.admin)

    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{before: [request(ctx.client, "/v2/salesorders")]},
      tenant: tenant.id,
      actor: ctx.admin
    )
    |> Ash.update!(tenant: tenant.id)

    {:ok, ready} = Releases.create(tenant.id, ctx.admin, name: "New ERP address")
    ready
  end

  describe "Configure alerts" do
    test "a rule says what it watches, saves another environment and copies to one", ctx do
      {:ok, saved} = Environment.ensure_saved(ctx.tenant.id)
      {:ok, view, _html} = live(ctx.conn, "/alerts/rules")

      assert has_element?(view, "#own-watches-#{ctx.rule.id}", "Live")

      view |> element("#own-#{ctx.rule.id}") |> render_click()

      view
      |> form("#own-form-#{ctx.rule.id}", %{"rule" => %{"environment" => saved.id}})
      |> render_submit()

      assert {:ok, %{environment_id: environment_id}} =
               Settings.own_rule(ctx.tenant.id, ctx.admin, ctx.rule.id)

      assert environment_id == saved.id
      assert has_element?(view, "#own-watches-#{ctx.rule.id}", saved.name)

      view |> element("#own-copy-off-#{ctx.rule.id}-live") |> render_click()
      assert render(view) =~ "is turned off"

      {:ok, rules} = Settings.own_rules(ctx.tenant.id, ctx.admin)
      copy = Enum.find(rules, &(&1.id != ctx.rule.id))
      assert copy.name == ctx.rule.name
      assert copy.environment_id == nil
      assert copy.enabled == false
      assert copy.conditions == ctx.rule.conditions
    end

    test "?rule= opens the rule", ctx do
      {:ok, view, _html} = live(ctx.conn, "/alerts/rules?rule=#{ctx.rule.id}")
      assert has_element?(view, "#own-form-#{ctx.rule.id}")
    end

    test "a rule whose pipeline makes none of its calls any more says so", ctx do
      ctx.pipeline
      |> Ash.Changeset.for_update(:update, %{before: [request(ctx.client, "/v2/salesorders")]},
        tenant: ctx.tenant.id,
        actor: ctx.admin
      )
      |> Ash.update!(tenant: ctx.tenant.id)

      {:ok, view, _html} = live(ctx.conn, "/alerts/rules")
      assert has_element?(view, "#own-matches-nothing-#{ctx.rule.id}", "Matches no call")
    end
  end

  describe "the Releases tab" do
    test "Activate… shows the rule, Also watch fixes it, and Activate goes ahead", ctx do
      ready = release_moving_the_step(ctx)
      {:ok, view, _html} = live(ctx.conn, ~p"/pipelines?pipelines_tab=releases")

      assert has_element?(view, "#release-touches-alerts-#{ready.id}", "Touches 1 alert rule")
      refute has_element?(view, "#release-activate-#{ready.id}")

      view |> element("#release-variables-#{ready.id}") |> render_click()
      row = view |> element("#release-alert-#{ctx.rule.id}") |> render()
      assert row =~ "Will match no call"
      assert row =~ "The step calls POST /v2/salesorders"
      assert has_element?(view, "#release-alerts-go", "Activate anyway")

      view |> element("#release-alert-also-#{ctx.rule.id}") |> render_click()
      assert view |> element("#release-alert-#{ctx.rule.id}") |> render() =~ "Keeps matching"
      assert has_element?(view, "#release-alerts-go", "Activate")
      refute has_element?(view, "#release-alerts-go", "anyway")

      {:ok, rule} = Settings.own_rule(ctx.tenant.id, ctx.admin, ctx.rule.id)
      assert Enum.any?(rule.conditions, &(&1["operator"] == "regex"))

      view |> element("#release-alerts-go") |> render_click()
      assert has_element?(view, "#release-status-#{ready.id}", "Active")
      refute has_element?(view, "#release-alerts-after")
    end

    test "Leave it for now, then Activate anyway names the rule afterwards", ctx do
      ready = release_moving_the_step(ctx)
      {:ok, view, _html} = live(ctx.conn, ~p"/pipelines?pipelines_tab=releases")

      view |> element("#release-variables-#{ready.id}") |> render_click()
      view |> element("#release-alert-leave-#{ctx.rule.id}") |> render_click()
      assert has_element?(view, "#release-alert-#{ctx.rule.id}", "Left for now")
      assert has_element?(view, "#release-alerts-go", "Activate")
      refute has_element?(view, "#release-alerts-go", "anyway")

      view |> element("#release-alerts-go") |> render_click()
      assert has_element?(view, "#release-alerts-after", "Orders are slow into the ERP")
    end

    test "Compare lists the rule and marks the step it watches", ctx do
      set_feature_flag(:workbench_enabled, true)
      ready = release_moving_the_step(ctx)

      {:ok, view, _html} = live_isolated(ctx.conn, AlterneraWeb.WorkbenchLive, session: %{})
      render_hook(view, "open", %{"item" => "release-compare:live..#{ready.id}"})

      p = "#p0-release-compare"
      assert has_element?(view, "#{p}-alert-#{ctx.rule.id}", "stops matching")
      assert has_element?(view, "#{p}-alert-#{ctx.rule.id}", "Orders are slow into the ERP")

      card = "#{p}-pipeline-#{ctx.pipeline.id}"
      view |> element("#{card}-toggle") |> render_click()
      assert view |> element("#{card}-details") |> render() =~ "1 rule watches this"
    end
  end
end
