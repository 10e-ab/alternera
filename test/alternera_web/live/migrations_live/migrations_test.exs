defmodule AlterneraWeb.MigrationsLive.MigrationsTest do
  @moduledoc """
  The Migrations screens: the list, the dialog, the page of one (who answers in
  each environment, comparing, deciding, proposing for the spec), and the part
  of a spec's and a request's page, which is there only with the feature on.
  Holding a pipeline is `MigrationUnitTest`'s, comparing `MigrationComparisonTest`'s.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.ReverseProxyTestHelpers, only: [create_reverse_site!: 2]
  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.DraftTokenFixtures
  alias Alternera.Licensing
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.EnvironmentSettings
  alias Alternera.Pipelines.MigrationUnit
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Specs.Library
  alias Alternera.TenantFeatures
  alias Alternera.Testing.Environment
  alias Alternera.Testing.MigrationComparison
  alias Alternera.UUIDv7TestHelper

  setup %{conn: conn} do
    tenant = create_tenant()
    actor = MaskingFixtures.member(tenant, "tenant_admin", %{name: "Admin"})
    host = "old-#{System.unique_integer([:positive])}.example.com"

    %{
      conn: log_in_user(conn, actor),
      tenant: tenant,
      actor: actor,
      host: host,
      site: create_reverse_site!(tenant, hostname: host, upstream_port: 9),
      pipeline:
        insert_pipeline(%{
          tenant_id: tenant.id,
          name: "Orders (new)",
          enabled: true,
          implementation: [
            %{
              "id" => "answer",
              "plugin" => "respond",
              "settings" => %{
                "status" => 200,
                "content_type" => "application/json",
                "body" => ~s({"state":"NEW"})
              }
            }
          ]
        })
    }
  end

  defp unit!(ctx, attrs \\ %{}) do
    MigrationUnit
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(%{name: "Orders", site_ids: [ctx.site.id], pipeline_id: ctx.pipeline.id}, attrs),
      actor: ctx.actor,
      tenant: ctx.tenant.id
    )
    |> Ash.create!()
  end

  defp answers!(ctx, status) do
    [step] = ctx.pipeline.implementation
    implement!(ctx, [put_in(step, ["settings", "status"], status)])
  end

  defp implement!(ctx, implementation) do
    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{implementation: implementation}, authorize?: false)
    |> Ash.update!(tenant: ctx.tenant.id)
  end

  defp spec!(ctx) do
    {:ok, spec} =
      Library.create(ctx.tenant.id, ctx.actor, %{name: "Webshop orders", features: ["Orders"]})

    spec
  end

  defp request!(ctx, attrs \\ %{}) do
    at = DateTime.add(DateTime.utc_now(), -60, :second)

    HttpExchange
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          reverse_site_id: ctx.site.id,
          correlation_id: "order-1",
          direction: :reverse,
          method: "GET",
          url: "https://#{ctx.host}/orders/1",
          status_code: 200,
          request_headers: %{},
          response_headers: %{"content-type" => "application/json"},
          response_content_type: "application/json",
          response_text_body: ~s({"state":"OLD"}),
          response_time_us: 1_000,
          client_ip: "127.0.0.1",
          requested_at: at,
          responded_at: at
        },
        attrs
      )
    )
    |> Ash.Changeset.force_change_attribute(:id, UUIDv7TestHelper.uuid7_from_datetime(at))
    |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
  end

  defp as(ctx, role) do
    user = MaskingFixtures.member(ctx.tenant, role, %{name: role})
    log_in_user(build_conn(), user)
  end

  test "a migration is made in the dialog, and opens", ctx do
    {:ok, view, html} = live(ctx.conn, ~p"/migrations")
    assert html =~ "No migrations yet"

    view |> element("#new-migration") |> render_click()
    assert has_element?(view, "#migration-sites", "Live (default)")

    assert has_element?(view, "#migration-conditions", "every request of the sites")

    # The conditions pipelines and tests have, without what no recorded request answers.
    refute has_element?(view, "#migration-add-condition option[value=client]")
    view |> element("#migration-add-condition") |> render_change(%{"condition_type" => "method"})
    view |> element("#migration-add-condition") |> render_change(%{"condition_type" => "path"})

    params = %{"name" => "Orders", "site_ids" => [ctx.site.id]}
    view |> form("#migration-form", migration: params) |> render_submit()
    assert has_element?(view, "#migration-form-error", "Fill in the Path Pattern")

    view |> element("#migration-condition-1-pattern") |> render_keyup(%{"value" => "/orders*"})

    view
    |> element("#migration-condition-1 select")
    |> render_change(%{"operator_1" => "wildcard"})

    view |> form("#migration-form", migration: params) |> render_submit()
    {path, _flash} = assert_redirect(view)

    {:ok, view, _html} = live(ctx.conn, path)
    assert has_element?(view, "#migration-next", "Add the new pipeline")
    assert has_element?(view, "#migration-in-live-answers", "The old platform answers")
    assert has_element?(view, "#migration-in-live", ctx.host)
    assert has_element?(view, "#migration-in-live li", "Done")

    # Edit shows them, and removing one is saved.
    view |> element("#migration-edit") |> render_click()
    assert has_element?(view, "#migration-condition-1-pattern[value='/orders*']")
    view |> element("#migration-condition-0-remove") |> render_click()
    view |> form("#migration-form", migration: params) |> render_submit()
    refute has_element?(view, "#migration-dialog")

    assert [%{conditions: [%{"type" => "path", "pattern" => "/orders*"}]}] =
             Ash.read!(MigrationUnit, authorize?: false, tenant: ctx.tenant.id)

    {:ok, view, _html} = live(ctx.conn, ~p"/migrations")
    assert has_element?(view, "#migrations-table", "/orders*")
    assert has_element?(view, "#migrations-table", "Needs a pipeline")
  end

  test "an environment is switched to the new pipeline, and back", ctx do
    unit = unit!(ctx, %{conditions: [%{"type" => "method", "value" => "POST"}]})
    {:ok, view, _html} = live(ctx.conn, ~p"/migrations/#{unit.id}")
    refute has_element?(view, "#migration-in-live li", "Keep checking")
    view |> element("#migration-compare-live") |> render_click()
    render_async(view, 10_000)

    view |> element("#migration-switch-live") |> render_click()

    assert has_element?(
             view,
             "#migration-switch-dialog",
             "Switch Live (default) to the new pipeline?"
           )

    view |> element("#migration-switch-confirm") |> render_click()
    refute has_element?(view, "#migration-switch-dialog")
    assert has_element?(view, "#migration-in-live-answers", "The new pipeline answers")
    assert has_element?(view, "#migration-compare-live[disabled][aria-checked=false]")
    assert has_element?(view, "#migration-in-live", "would do each request twice")
    assert has_element?(view, "#migration-next", "Mark Live (default) as done")
    assert has_element?(view, "#migration-in-live [aria-current=step]", "New pipeline answers")

    view |> element("#migration-finish-live", "Mark as done") |> render_click()
    assert has_element?(view, "#migration-in-live [aria-current=step]", "Done")
    assert has_element?(view, "#migration-next", "This migration is done.")
    view |> element("#migration-finish-live", "Not done yet") |> render_click()
    assert has_element?(view, "#migration-in-live [aria-current=step]", "New pipeline answers")
    view |> element("#migration-finish-live") |> render_click()

    # Switching back takes the mark away.
    view |> element("#migration-switch-live") |> render_click()
    view |> element("#migration-switch-confirm") |> render_click()
    assert has_element?(view, "#migration-in-live-answers", "The old platform answers")
    assert has_element?(view, "#migration-in-live [aria-current=step]", "Record")
  end

  test "comparing goes on after the switch where requests only read, until it is done", ctx do
    unit = unit!(ctx, %{conditions: [%{"type" => "method", "value" => "GET"}]})
    {:ok, view, _html} = live(ctx.conn, ~p"/migrations/#{unit.id}")
    assert has_element?(view, "#migration-in-live li", "Keep checking")
    view |> element("#migration-compare-live") |> render_click()
    render_async(view, 10_000)

    view |> element("#migration-switch-live") |> render_click()
    view |> element("#migration-switch-confirm") |> render_click()
    assert has_element?(view, "#migration-in-live-answers", "The new pipeline answers")
    assert has_element?(view, "#migration-compare-live[aria-checked=true]:not([disabled])")
    assert has_element?(view, "#migration-in-live [aria-current=step]", "Keep checking")
    assert has_element?(view, "#migration-in-live", "Sends copies")

    # Off, the pipeline answers all the same.
    view |> element("#migration-compare-live") |> render_click()
    assert has_element?(view, "#migration-in-live [aria-current=step]", "New pipeline answers")
    view |> element("#migration-compare-live") |> render_click()

    view |> element("#migration-finish-live") |> render_click()
    assert has_element?(view, "#migration-in-live [aria-current=step]", "Done")
    assert has_element?(view, "#migration-compare-live[disabled][aria-checked=false]")
  end

  test "what keeps it from being switched is said before anyone asks", ctx do
    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{enabled: false}, authorize?: false)
    |> Ash.update!(tenant: ctx.tenant.id)

    unit = unit!(ctx)
    {:ok, view, _html} = live(ctx.conn, ~p"/migrations/#{unit.id}")
    assert has_element?(view, "#migration-switch-live[disabled]")

    assert has_element?(
             view,
             "#migration-in-live-blocked",
             "Not possible yet: switch the pipeline Orders (new) on first."
           )

    assert has_element?(
             view,
             "#migration-in-live-blocked a[href='/pipelines/#{ctx.pipeline.id}/flow']"
           )
  end

  test "a refused switch says why in the dialog, without the field's name", ctx do
    unit = unit!(ctx)
    {:ok, view, _html} = live(ctx.conn, ~p"/migrations/#{unit.id}")
    view |> element("#migration-switch-live") |> render_click()
    assert has_element?(view, "#migration-switch-dialog", "Orders (new)")
    assert has_element?(view, "#migration-switch-dialog", ctx.host)

    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{enabled: false}, authorize?: false)
    |> Ash.update!(tenant: ctx.tenant.id)

    view |> element("#migration-switch-confirm") |> render_click()
    error = view |> element("#migration-switch-error") |> render()
    assert error =~ "Switch the pipeline Orders (new) on first."
    refute error =~ "Invalid value"
  end

  test "a compared migration whose pipeline is off is not called ready", ctx do
    request!(ctx, %{response_text_body: ~s({"state":"NEW"})})
    unit = unit!(ctx)
    {:ok, view, _html} = live(ctx.conn, ~p"/migrations/#{unit.id}")
    view |> element("#migration-compare-live") |> render_click()
    render_async(view, 10_000)
    {:ok, list, _html} = live(ctx.conn, ~p"/migrations")
    assert has_element?(list, "#migrations-table", "Ready to switch")

    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{enabled: false}, authorize?: false)
    |> Ash.update!(tenant: ctx.tenant.id)

    {:ok, list, _html} = live(ctx.conn, ~p"/migrations")
    refute has_element?(list, "#migrations-table", "Ready to switch")
    assert has_element?(list, "#migrations-table", "Pipeline is turned off")
    {:ok, view, _html} = live(ctx.conn, ~p"/migrations/#{unit.id}")
    assert has_element?(view, "#migration-next", "To switch Live (default), switch the pipeline")
  end

  test "a pipeline turned off after the switch is said not to run", ctx do
    unit = unit!(ctx)
    {:ok, view, _html} = live(ctx.conn, ~p"/migrations/#{unit.id}")
    view |> element("#migration-switch-live") |> render_click()
    view |> element("#migration-switch-confirm") |> render_click()
    assert has_element?(view, "#migration-in-live-answers", "The new pipeline answers")
    refute has_element?(view, "#migration-in-live-stopped")

    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{enabled: false}, authorize?: false)
    |> Ash.update!(tenant: ctx.tenant.id)

    {:ok, view, _html} = live(ctx.conn, ~p"/migrations/#{unit.id}")
    assert has_element?(view, "#migration-in-live-answers", "The new pipeline does not run")
    assert has_element?(view, "#migration-in-live-stopped", "turned off")
    assert has_element?(view, "#migration-next", "Turn the new pipeline on in Live (default)")
    {:ok, view, _html} = live(ctx.conn, ~p"/migrations")
    assert has_element?(view, "#migrations-table", "Does not run in Live (default)")
  end

  test "an edit keeps what the migration belongs to when its feature is off", ctx do
    spec = spec!(ctx)

    # The other feature has something to offer.
    DraftTokenFixtures.request!(ctx.tenant, ctx.actor)
    unit = unit!(ctx, %{spec_id: spec.id})
    {:ok, _tenant} = TenantFeatures.put(ctx.tenant, :specs, false, ctx.actor)
    {:ok, view, _html} = live(ctx.conn, ~p"/migrations/#{unit.id}")
    view |> element("#migration-edit") |> render_click()
    view |> form("#migration-form", migration: %{name: "Renamed"}) |> render_submit()

    assert %{name: "Renamed", spec_id: id} =
             Ash.reload!(unit, authorize?: false, tenant: ctx.tenant.id)

    assert id == spec.id
  end

  test "Compare lists what differs, and an accepted difference reaches the spec's request", ctx do
    request!(ctx)
    spec = spec!(ctx)
    unit = unit!(ctx, %{spec_id: spec.id})
    {:ok, view, _html} = live(ctx.conn, ~p"/migrations/#{unit.id}")

    view |> element("#migration-compare-live") |> render_click()
    render_async(view, 10_000)
    assert has_element?(view, "#migration-in-live", "1 of 1 differ")
    assert has_element?(view, "#migration-differences", "Body $.state differs")
    assert has_element?(view, "#migration-next", "Review the open difference.")

    view |> element("button", "Accept the new way") |> render_click()
    assert has_element?(view, "#migration-in-live", "1 of 1 differ, all reviewed")
    refute has_element?(view, "#migration-in-live", "the same")
    view |> element("#migration-propose-last") |> render_click()
    assert has_element?(view, "#migration-propose-dialog", "Webshop orders")
    view |> form("#migration-propose-form", text: "The state is NEW.") |> render_submit()
    refute has_element?(view, "#migration-propose-dialog")

    %{request: request, spec_id: nil} =
      Ash.reload!(unit, load: [:request], authorize?: false, tenant: ctx.tenant.id)

    assert request.spec_id == spec.id
    assert [%{"kind" => "added", "text" => "The state is NEW."}] = request.scenario_changes
    assert has_element?(view, "#migration-request", request.title)

    # Opened again, the request no longer says it.
    view |> element("#migration-tabs [data-tab-item]", "Accepted") |> render_click()
    view |> element("button", "Open again") |> render_click()
    request = Ash.reload!(request, authorize?: false, tenant: ctx.tenant.id)
    assert request.scenario_changes == []

    # The spec lists the migration through the request, the request its own.
    {:ok, view, _html} = live(ctx.conn, ~p"/specs/#{spec.id}?section=migrations")
    assert has_element?(view, "#spec-migrations-table", request.title)
    {:ok, view, _html} = live(ctx.conn, ~p"/requests/#{request.id}?tab=migrations")
    assert has_element?(view, "#request-migrations-table", "Orders")
  end

  test "a failure is accepted only in its dialog, and is still said after it", ctx do
    request!(ctx)
    answers!(ctx, 502)
    unit = unit!(ctx)
    {:ok, view, _html} = live(ctx.conn, ~p"/migrations/#{unit.id}")
    view |> element("#migration-compare-live") |> render_click()
    render_async(view, 10_000)
    assert has_element?(view, "#migration-differences", "Status 200 → 502")

    view |> element("button", "Accept the failure…") |> render_click()
    assert has_element?(view, "#migration-failure-dialog", "Live (default): 1 of 1 request")
    assert has_element?(view, "#migration-in-live", "1 of 1 differ")
    refute has_element?(view, "#migration-in-live", "reviewed")

    view |> element("#migration-failure-confirm") |> render_click()
    refute has_element?(view, "#migration-failure-dialog")
    assert has_element?(view, "#migration-in-live", "1 of 1 fail, all reviewed")
    assert has_element?(view, "#migration-next", "The new pipeline fails on 1 of 1 request.")
    view |> element("#migration-switch-live") |> render_click()
    assert has_element?(view, "#migration-switch-facts", "fails on 1 of 1 request")

    {:ok, view, _html} = live(ctx.conn, ~p"/migrations")
    assert has_element?(view, "#migrations-table", "Fails in Live (default), reviewed")
    refute has_element?(view, "#migrations-table", "Ready to switch")
  end

  test "a site without recorded backend calls is never ready to switch", ctx do
    request!(ctx)
    client = create_client(ctx.tenant, %{pipelines_may_act_as: true})

    call = %{
      "id" => "stock",
      "plugin" => "request",
      "settings" => %{
        "method" => "GET",
        "url" => "https://stock.example.com/items",
        "as_client_id" => client.id,
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "stock"}}]
      }
    }

    implement!(ctx, [call | ctx.pipeline.implementation])
    unit = unit!(ctx)
    {:ok, view, _html} = live(ctx.conn, ~p"/migrations/#{unit.id}")
    view |> element("#migration-compare-live") |> render_click()
    render_async(view, 10_000)

    assert has_element?(view, "#migration-in-live", "1 of 1 not compared")
    assert has_element?(view, "#migration-differences", "The recording has no backend calls")
    refute has_element?(view, "#migration-differences button", "Accept the")
    assert has_element?(view, "#migration-next", "No request in Live (default)")

    view |> element("button", "Ignore from now on") |> render_click()
    assert has_element?(view, "#migration-next", "could be compared")
    {:ok, view, _html} = live(ctx.conn, ~p"/migrations")
    assert has_element?(view, "#migrations-table", "Not compared in Live (default)")
  end

  test "a difference says which environments it comes from, and one can be chosen", ctx do
    Licensing.put_test_override(
      :features,
      Map.merge(Map.new(Licensing.configured_features()), %{environments: true})
    )

    on_exit(fn ->
      Licensing.delete_test_override(:features)
      EnvironmentSettings.clear()
    end)

    environment =
      Environment
      |> Ash.Changeset.for_create(:create, %{name: "Test", source: :saves}, tenant: ctx.tenant.id)
      |> Ash.create!(authorize?: false)

    host = "test-#{ctx.host}"

    site =
      ctx.tenant
      |> create_reverse_site!(hostname: host, upstream_port: 9)
      |> Ash.Changeset.for_update(:update, %{environment_id: environment.id})
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

    # The state differs in both, the total only in Test.
    request!(ctx)
    request!(ctx, %{response_text_body: ~s({"state":"NEW"}), correlation_id: "order-2"})
    there = %{reverse_site_id: site.id, url: "https://#{host}/orders/1"}

    request!(
      ctx,
      Map.merge(there, %{
        correlation_id: "order-3",
        response_text_body: ~s({"state":"OLD","total":7})
      })
    )

    unit = unit!(ctx, %{site_ids: [ctx.site.id, site.id]})
    {:ok, view, _html} = live(ctx.conn, ~p"/migrations/#{unit.id}")

    for key <- ["live", environment.id] do
      view |> element("#migration-compare-#{key}") |> render_click()
      render_async(view, 10_000)
    end

    {:ok, findings} = MigrationComparison.findings(unit, ctx.actor)
    row = &"#finding-#{Enum.find(findings, fn finding -> finding.name == &1 end).id}"
    live = "[data-environment=live]"
    test = "[data-environment='#{environment.id}']"

    assert has_element?(view, "#{row.("$.state")} #{live}", "Live (default): 1 of 2 requests")
    assert has_element?(view, "#{row.("$.state")} #{test}", "Test: 1 of 1 request")
    assert has_element?(view, "#{row.("$.total")} #{test}", "Test: 1 of 1 request")
    refute has_element?(view, "#{row.("$.total")} #{live}")
    assert has_element?(view, "#{row.("$.total")} a", "Open the newest request in Test")
    assert has_element?(view, row.("$.total"), "Counts in Test and Live (default)")

    view |> element("#migration-show-live") |> render_click()
    assert has_element?(view, "#migration-show-in option[value=live][selected]")
    refute has_element?(view, row.("$.total"))
    refute has_element?(view, "#{row.("$.state")} #{test}")
    assert has_element?(view, "#{row.("$.state")} a", "Open the newest request in Live (default)")

    view |> form("#migration-show-in", environment: environment.id) |> render_change()
    assert has_element?(view, row.("$.total"))
    view |> form("#migration-show-in", environment: "") |> render_change()
    assert has_element?(view, "#{row.("$.state")} #{live}")
  end

  test "a spec starts a migration, only where the tenant has migrations", ctx do
    spec = spec!(ctx)
    {:ok, view, _html} = live(ctx.conn, ~p"/specs/#{spec.id}?section=migrations")
    assert has_element?(view, "#spec-migrations-none")
    view |> element("#spec-migrations-new") |> render_click()

    view
    |> form("#migration-form", migration: %{"name" => "Orders", "site_ids" => [ctx.site.id]})
    |> render_submit()

    assert_redirect(view)

    [unit] = Ash.read!(MigrationUnit, authorize?: false, tenant: ctx.tenant.id)
    assert unit.spec_id == spec.id

    {:ok, _tenant} = TenantFeatures.put(ctx.tenant, :migrations, false, ctx.actor)
    {:ok, view, _html} = live(ctx.conn, ~p"/specs/#{spec.id}?section=migrations")
    refute has_element?(view, "#spec-migrations")
    refute has_element?(view, "#spec-nav button", "Migrations")
  end

  test "a reader sees it and changes nothing", ctx do
    unit = unit!(ctx)
    {:ok, view, _html} = live(as(ctx, "log_viewer"), ~p"/migrations/#{unit.id}")
    assert has_element?(view, "#migration-in-live-answers", "The old platform answers")
    refute has_element?(view, "#migration-switch-live")
    refute has_element?(view, "#migration-finish-live")
    refute has_element?(view, "#migration-actions")
    assert has_element?(view, "#migration-compare-live[disabled]")

    [%{id: site_id}] = Ash.load!(unit, :sites, authorize?: false, tenant: ctx.tenant.id).sites
    assert render_hook(view, "ask_switch", %{"id" => site_id}) =~ "permission"
    refute has_element?(view, "#migration-switch-dialog")
  end
end
