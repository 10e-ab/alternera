defmodule AlterneraWeb.PipelinesLive.FlowDraftAlertsTest do
  @moduledoc """
  Alerts in a request's draft of a pipeline (`AlertsHere` with the draft,
  `Alerts.DraftRules`): a rule changed, added, removed and taken back there
  while the live rules stay as they are; what History, the request's page and
  the question before it goes live say about them; and the pipeline's own view
  of the changes that wait for a release.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.DraftTokenFixtures, only: [release_control!: 2]
  import Alternera.TestHelpers

  alias Alternera.Alerts.DraftRules
  alias Alternera.Alerts.Settings
  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Releases

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})
    admin = MaskingFixtures.member(tenant, "tenant_admin")
    developer = MaskingFixtures.member(tenant, "developer")

    {:ok, type} =
      Types.create(tenant.id, admin, %{key: "request", name: "Request"}, [
        %{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}
      ])

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Orders #{System.unique_integer([:positive])}",
        host_pattern: "orders.example",
        implementation: [%{"id" => "up", "type" => "upstream"}]
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, request} = Submissions.start(tenant.id, admin, type.id, "Fewer alerts", %{}, [])
    {:ok, request} = Submissions.get(tenant.id, admin, request.id)
    {:ok, _link} = Submissions.link(request, admin, :pipeline, pipeline.id)
    {:ok, request} = Submissions.get(tenant.id, admin, request.id)
    {:ok, draft} = Drafts.take(request, pipeline.id, admin)

    {:ok, rule} =
      Settings.create_own_rule(tenant.id, admin, %{
        name: "Orders fail",
        scope: :pipeline,
        ref: to_string(pipeline.id),
        ref_name: pipeline.name,
        amount: 3
      })

    {:ok,
     tenant: tenant,
     admin: admin,
     developer: developer,
     pipeline: pipeline,
     request: request,
     draft: draft,
     rule: rule,
     anonymous: conn,
     conn: log_in_user(conn, admin)}
  end

  defp open(conn, ctx, tab \\ "alerts") do
    {:ok, view, _html} =
      live(
        conn,
        ~p"/pipelines/#{ctx.pipeline}/flow?#{[request_draft: ctx.request.id, pipeline_tab: tab]}"
      )

    view
  end

  defp live_rules(ctx) do
    {:ok, rules} = Settings.own_rules(ctx.tenant.id, ctx.admin)
    Enum.map(rules, &{&1.name, &1.amount, &1.enabled})
  end

  defp click(view, id), do: view |> element("#pipeline-flow-alerts-" <> id) |> render_click()
  defp shown?(view, id), do: has_element?(view, "#pipeline-flow-alerts-" <> id)

  defp change!(ctx, attrs \\ %{amount: 9}),
    do: {:ok, _entry} = DraftRules.save(ctx.draft, ctx.rule.id, attrs, ctx.admin)

  test "a rule is changed in the draft, marked, and taken back; the live one stays", ctx do
    view = open(ctx.conn, ctx)
    refute shown?(view, "before")
    refute shown?(view, "rule-#{ctx.rule.id}-mark")

    click(view, "rule-#{ctx.rule.id}-edit")
    view |> form("#pipeline-flow-alerts-form", rule: %{amount: "9"}) |> render_submit()

    assert view |> element("#pipeline-flow-alerts-rule-#{ctx.rule.id}-mark") |> render() =~
             "changed"

    # Only what the person changed: who is told was not touched.
    assert view |> element("#pipeline-flow-alerts-rule-#{ctx.rule.id}-what") |> render() =~
             "Changed: how many."

    assert view |> element("#pipeline-flow-alerts-rule-#{ctx.rule.id}-was") |> render() =~
             "More than 3"

    assert view |> element("#pipeline-flow-mode-alerts-changed") |> render() =~ "1 changed"
    assert live_rules(ctx) == [{"Orders fail", 3, true}]

    click(view, "rule-#{ctx.rule.id}-undo")
    refute shown?(view, "rule-#{ctx.rule.id}-mark")
    refute has_element?(view, "#pipeline-flow-mode-alerts-changed")
  end

  test "a rule is added and one removed in the draft", ctx do
    view = open(ctx.conn, ctx)
    click(view, "new")

    view
    |> form("#pipeline-flow-alerts-form", rule: %{name: "Too slow", amount: "1"})
    |> render_submit()

    click(view, "rule-#{ctx.rule.id}-remove")

    assert view |> element("#pipeline-flow-alerts-rule-#{ctx.rule.id}-mark") |> render() =~
             "removed"

    refute shown?(view, "rule-#{ctx.rule.id}-edit")

    {:ok, changed} = DraftRules.changed(ctx.draft, ctx.admin)

    assert ["Orders fail": :remove, "Too slow": :add] ==
             for(%{row: row} <- changed, do: {String.to_atom(row.name), row.kind})

    assert live_rules(ctx) == [{"Orders fail", 3, true}]
  end

  test "a developer prepares the change; a log viewer only reads", ctx do
    view = ctx.anonymous |> log_in_user(ctx.developer) |> open(ctx)
    click(view, "rule-switch-#{ctx.rule.id}")
    assert shown?(view, "rule-#{ctx.rule.id}-mark")

    viewer = MaskingFixtures.member(ctx.tenant, "log_viewer")
    view = ctx.anonymous |> log_in_user(viewer) |> open(ctx)
    assert shown?(view, "rule-#{ctx.rule.id}-mark")
    refute shown?(view, "rule-#{ctx.rule.id}-edit")
    refute shown?(view, "rule-#{ctx.rule.id}-undo")
    refute shown?(view, "new")
  end

  test "what somebody else changes in the draft shows at once", ctx do
    view = open(ctx.conn, ctx)
    change!(ctx)
    render(view)
    assert shown?(view, "rule-#{ctx.rule.id}-mark")
  end

  test "the same field changed in both places is settled by a person", ctx do
    change!(ctx)
    {:ok, _rule} = Settings.update_own_rule(ctx.rule, ctx.admin, %{amount: 5})

    view = open(ctx.conn, ctx)

    assert view |> element("#pipeline-flow-alerts-rule-#{ctx.rule.id}-clash") |> render() =~
             "How many: 9 here, 5 in the live rule."

    click(view, "rule-#{ctx.rule.id}-pick-mine")
    refute shown?(view, "rule-#{ctx.rule.id}-clash")
    assert shown?(view, "rule-#{ctx.rule.id}-mark")
  end

  test "a rule on a host keeps its host when something else of it is edited", ctx do
    {:ok, rule} =
      Settings.create_own_rule(ctx.tenant.id, ctx.admin, %{
        name: "Host",
        scope: :host,
        ref: "erp.example",
        ref_name: "erp.example",
        made_by: to_string(ctx.pipeline.id),
        amount: 3
      })

    view = open(ctx.conn, ctx)
    click(view, "rule-#{rule.id}-edit")
    view |> form("#pipeline-flow-alerts-form", rule: %{window: "20"}) |> render_submit()

    {:ok, [entry]} = DraftRules.changed(ctx.draft, ctx.admin)
    assert entry.row.fields == %{"window" => 20}
    assert {entry.rule.scope, entry.rule.ref} == {:host, "erp.example"}
  end

  test "History and the question before it goes live name the rules", ctx do
    change!(ctx)
    view = open(ctx.conn, ctx, "history")

    html = view |> element("#pipeline-flow-history-alert-rules") |> render()
    assert html =~ "Orders fail"
    assert html =~ "how many"
    refute render(view) =~ "the draft is the same as"

    view = open(ctx.conn, ctx, "configuration")
    assert view |> element("#pipeline-flow-into-pipeline") |> render() =~ "Orders fail"
  end

  test "a developer is told why it stops, an admin makes it live", ctx do
    change!(ctx)
    view = ctx.anonymous |> log_in_user(ctx.developer) |> open(ctx, "configuration")
    html = view |> element("#pipeline-flow-into-pipeline") |> render_click()
    assert html =~ "only a tenant admin may do that"
    assert live_rules(ctx) == [{"Orders fail", 3, true}]

    {:ok, view, _html} = live(ctx.conn, ~p"/requests/#{ctx.request.id}?tab=draft")

    assert view |> element("#request-draft-#{ctx.draft.id}-about") |> render() =~
             "1 alert rule changed"

    html = view |> element("#request-draft-#{ctx.draft.id}-into-pipeline") |> render_click()
    assert html =~ "1 alert rule changed with it."
    assert live_rules(ctx) == [{"Orders fail", 9, true}]
  end

  test "with release control the change waits, shown on the pipeline and dropped there", ctx do
    release_control!(ctx.tenant, true)

    change!(ctx)
    {:ok, result} = Drafts.put_into_pipeline(ctx.draft, ctx.developer)
    assert result.alert_rules == %{live: 0, waiting: 1}

    {:ok, view, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.pipeline}/flow?pipeline_tab=alerts")
    html = view |> element("#pipeline-flow-alerts-waiting") |> render()
    assert html =~ "Fewer alerts"
    assert html =~ "More than 9"
    refute shown?(view, "waiting-make-live")

    {:ok, release} = Releases.create(ctx.tenant.id, ctx.admin, %{name: "Fewer"})
    id = "#release-changes-alerts-#{release.id}"

    {:ok, releases, _html} = live(ctx.conn, ~p"/pipelines?pipelines_tab=releases")
    html = releases |> element(id) |> render()
    assert html =~ "Changes 1 alert rule"
    assert html =~ "Orders fail"
    refute html =~ "Only a tenant admin"

    {:ok, releases, _html} =
      ctx.anonymous
      |> log_in_user(ctx.developer)
      |> live(~p"/pipelines?pipelines_tab=releases")

    assert releases |> element(id) |> render() =~ "Only a tenant admin can make it live."

    view |> element("#pipeline-flow-alerts-waiting button", "Drop the change") |> render_click()
    refute shown?(view, "waiting")
    assert live_rules(ctx) == [{"Orders fail", 3, true}]
  end
end
