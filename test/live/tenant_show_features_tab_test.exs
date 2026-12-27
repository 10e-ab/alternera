defmodule AlterneraWeb.TenantShowFeaturesTabTest do
  @moduledoc """
  The tenant page's Features entry (`TenantShow.FeaturesTab`): a switch per
  feature, the dialog when something is active, and the typed name for Pipelines
  and Tests.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.PipelineFactory
  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.Pipelines.Releases
  alias Alternera.TenantFeatures

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    %{
      conn: log_in_user(conn, user),
      tenant: tenant,
      user: user,
      path: "/tenants/#{tenant.id}?tenants_tab=features"
    }
  end

  test "nothing active: off at once, and on again", %{conn: conn, tenant: tenant, path: path} do
    {:ok, view, _html} = live(conn, path)
    assert has_element?(view, "#feature-switch-pipelines[aria-checked='true']")

    view |> element("#feature-switch-pipelines") |> render_click()
    refute has_element?(view, "#feature-off-modal")
    assert has_element?(view, "#feature-switch-pipelines[aria-checked='false']")
    assert TenantFeatures.off?(tenant.id, :pipelines)

    view |> element("#feature-switch-pipelines") |> render_click()
    assert has_element?(view, "#feature-switch-pipelines[aria-checked='true']")
    refute TenantFeatures.off?(tenant.id, :pipelines)
  end

  test "active pipelines: asks, and wants the tenant's name", ctx do
    insert_pipeline(%{
      tenant_id: ctx.tenant.id,
      name: "one",
      host_pattern: "a.local",
      enabled: true,
      priority: 1,
      conditions: []
    })

    {:ok, view, _html} = live(ctx.conn, ctx.path)
    view |> element("#feature-switch-pipelines") |> render_click()

    assert has_element?(view, "#feature-off-warning", "1 active pipeline will stop working")
    assert has_element?(view, "#feature-off-show[href^='/pipelines']")
    assert has_element?(view, "#feature-off-confirm[disabled]")
    refute TenantFeatures.off?(ctx.tenant.id, :pipelines)

    # The server checks the name too.
    view |> element("#feature-off-form") |> render_submit(%{name: "wrong"})
    refute TenantFeatures.off?(ctx.tenant.id, :pipelines)

    view |> element("#feature-off-form") |> render_change(%{name: ctx.tenant.name})
    assert has_element?(view, "#feature-off-confirm:not([disabled])")
    view |> element("#feature-off-form") |> render_submit(%{name: ctx.tenant.name})

    refute has_element?(view, "#feature-off-form")
    assert has_element?(view, "#feature-switch-pipelines[aria-checked='false']")
    assert TenantFeatures.off?(ctx.tenant.id, :pipelines)
  end

  test "alerts watch by default: asks without the name, and Cancel changes nothing", ctx do
    {:ok, view, _html} = live(ctx.conn, ctx.path)
    view |> element("#feature-switch-alerts") |> render_click()
    assert has_element?(view, "#feature-off-warning", "will stop watching")
    refute has_element?(view, "#feature-off-name")

    view |> element("#feature-off-cancel") |> render_click()
    refute has_element?(view, "#feature-off-form")
    refute TenantFeatures.off?(ctx.tenant.id, :alerts)

    view |> element("#feature-switch-alerts") |> render_click()
    view |> element("#feature-off-form") |> render_submit()
    assert TenantFeatures.off?(ctx.tenant.id, :alerts)
  end

  test "Releases, not in use: off at once, and its page goes from Pipelines", ctx do
    {:ok, pipelines, _html} = live(ctx.conn, "/pipelines")
    assert has_element?(pipelines, "#pipelines-tabs [phx-value-tab='releases']")

    {:ok, view, _html} = live(ctx.conn, ctx.path)
    assert has_element?(view, "[phx-value-tab='git_repository']")
    view |> element("#feature-switch-releases") |> render_click()
    assert has_element?(view, "#feature-switch-releases[aria-checked='false']")
    assert TenantFeatures.off?(ctx.tenant.id, :releases)
    refute has_element?(view, "[phx-value-tab='git_repository']")
    assert has_element?(view, "[phx-value-tab='environments']")

    {:ok, pipelines, _html} = live(ctx.conn, "/pipelines")
    refute has_element?(pipelines, "#pipelines-tabs [phx-value-tab='releases']")
    assert has_element?(pipelines, "#pipelines-tabs [phx-value-tab='apis']")
  end

  test "Releases, in use: says what to do first and cannot be confirmed", ctx do
    {:ok, _} = Releases.turn_on(ctx.tenant, ctx.user)

    {:ok, view, _html} = live(ctx.conn, ctx.path)
    view |> element("#feature-switch-releases") |> render_click()

    assert has_element?(view, "#feature-off-warning", "Release control is on")
    assert has_element?(view, "#feature-off-show[href*='pipelines_tab=releases']")
    refute has_element?(view, "#feature-off-confirm")

    # Not by a pushed event either.
    view |> element("#feature-off-form") |> render_submit()
    refute TenantFeatures.off?(ctx.tenant.id, :releases)

    view |> element("#feature-off-cancel", "Close") |> render_click()
    assert has_element?(view, "#feature-switch-releases[aria-checked='true']")
  end

  test "a feature the installation lacks has a reason in place of a switch", ctx do
    set_feature_flag(:observatory_enabled, false)
    {:ok, view, _html} = live(ctx.conn, ctx.path)
    assert has_element?(view, "#feature-observatory[data-state='installation']")
    refute has_element?(view, "#feature-switch-observatory")
  end
end
