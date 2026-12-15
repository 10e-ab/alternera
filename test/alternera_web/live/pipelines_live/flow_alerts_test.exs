defmodule AlterneraWeb.PipelinesLive.FlowAlertsTest do
  @moduledoc """
  The flow's Alerts view (`FlowAlerts`, `AlertsHere`): the pipeline's open
  alerts and what raises them left of the diagram, a mark on each step
  something watches, a rule lighting its steps, and a new rule filled in
  from a Request step clicked.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Alerts.{About, Book, Settings}
  alias Alternera.Landscape.Systems
  alias Alternera.Pipelines.Pipeline
  alias Alternera.SystemActor

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "flow-alerts-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    {:ok, erp} =
      Systems.create(tenant.id, user, %{key: "erp", name: "ERP"}, [
        %{host_pattern: "api.erp.example"}
      ])

    client =
      create_client(tenant, %{
        auth_methods: [:password],
        auth_match: :any,
        pipelines_may_act_as: true
      })

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "orders-to-erp",
          host_pattern: "flow-alerts-#{tenant.id}.example.com",
          before: [
            %{
              "id" => "send",
              "plugin" => "request",
              "description" => "Send the order",
              "settings" => %{
                "method" => "POST",
                "url" => "https://api.erp.example/orders/{id}",
                "as_client_id" => client.id
              }
            },
            %{
              "id" => "raise",
              "plugin" => "raise_alert",
              "settings" => %{"title" => "Orders are not reaching the ERP"}
            }
          ],
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, open, :new} =
      Book.raise_alert(
        tenant.id,
        [About.pipeline(pipeline.id, pipeline.name)],
        SystemActor.new(),
        %{
          "title" => "Orders are not reaching the ERP",
          "raised_by_kind" => :pipeline,
          "raised_by" => pipeline.name
        }
      )

    {:ok,
     conn: log_in_user(conn, user),
     user: user,
     tenant: tenant,
     pipeline: pipeline,
     erp: erp,
     open: open}
  end

  defp alerts(conn, pipeline) do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    assert view |> element("#pipeline-flow-mode-alerts-open") |> render() =~ "1 open"
    view |> element("#pipeline-flow-mode-alerts") |> render_click()
    view
  end

  test "the view lists the open alert and the step that raises it, and marks the step", ctx do
    view = alerts(ctx.conn, ctx.pipeline)

    assert has_element?(view, "#pipeline-flow-alerts-open-#{ctx.open.id}")
    assert has_element?(view, "#pipeline-flow-alerts-step-#{ctx.pipeline.id}-raise")
    assert view |> element("#pipeline-flow-node-before\\/1-alert-mark") |> render() =~ "Open"
    assert has_element?(view, ~s([data-flow-node="before/1"][data-alert-lit]))

    {:ok, _view, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.pipeline}/flow?pipeline_tab=alerts")
  end

  test "a Request step clicked fills in a new rule, which then watches it", ctx do
    view = alerts(ctx.conn, ctx.pipeline)
    view |> element("#pipeline-flow-alerts-new") |> render_click()

    render_click(view, "select_node", %{"path" => "before/0"})
    assert view |> element("#pipeline-flow-alerts-form-picked") |> render() =~ "Send the order"
    assert view |> element("#pipeline-flow-alerts-form-about") |> render() =~ "ERP"

    view |> form("#pipeline-flow-alerts-form", rule: %{amount: "2"}) |> render_submit()

    {:ok, [rule]} = Settings.own_rules(ctx.tenant.id, ctx.user)
    assert {rule.scope, rule.system_id, rule.made_by} == {:system, ctx.erp.id, ctx.pipeline.id}

    assert [
             %{"type" => "path", "operator" => "template"},
             %{"type" => "method", "value" => "POST"}
           ] =
             rule.conditions

    assert view |> element("#pipeline-flow-node-before\\/0-alert-mark") |> render() =~ "1 rule"

    view |> element("#pipeline-flow-alerts-rule-#{rule.id}") |> render_click()
    assert has_element?(view, ~s([data-flow-node="before/0"][data-alert-lit]))
  end
end
