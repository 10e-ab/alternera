defmodule AlterneraProxyWeb.WorkbenchApiDefinitionMakeActiveTest do
  @moduledoc """
  Make active on an API definition's Releases sub-tab
  (`Workbench.ApiDefinitionItem`) under release control: the confirm says
  the version goes live with the next pipeline release, and the Active
  version is not marked Live until a pipeline release takes it, and the
  APIs tab says so on the definition's line.
  """

  # async: false — release control is read from SettingsCache by the LiveView
  # process, which only the shared cache reaches.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions.Versions
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxyWeb.Workbench.ApiDefinitionItem
  alias AlterneraProxyWeb.WorkbenchLive

  setup %{conn: conn} do
    set_feature_flag(:workbench_enabled, true)
    raise_module_level(WorkbenchLive, :info)
    raise_module_level(ApiDefinitionItem, :error)

    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    {:ok, definition} =
      ApiDefinition.create(
        %{
          tenant_id: tenant.id,
          name: "Shop",
          namespace: "shop",
          hosts: ["shop.example.com"],
          document: %{
            "openapi" => "3.1.0",
            "info" => %{"title" => "Shop", "version" => "1"},
            "paths" => %{
              "/orders" => %{"get" => %{"responses" => %{"200" => %{"description" => "ok"}}}}
            }
          }
        },
        actor: user,
        tenant: tenant.id
      )

    {:ok, release} = Versions.release(tenant.id, definition.id, "1.0.0", actor: user)
    {:ok, _tenant} = Releases.turn_on(tenant, user)

    {:ok,
     conn: log_in_user(conn, user),
     tenant: tenant,
     user: user,
     definition: definition,
     release: release}
  end

  test "the Active version waits for the next pipeline release", ctx do
    {:ok, view, _html} = live_isolated(ctx.conn, WorkbenchLive, session: %{})
    render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})

    render_hook(view, "open", %{
      "item" => ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id)
    })

    view |> element("#p0-api-definition-tabs button[phx-value-tab=releases]") |> render_click()

    button = "#p0-api-definition-make-active-#{ctx.release.id}"

    assert has_element?(
             view,
             "#{button}[data-confirm*='Goes live with the next pipeline release.']"
           )

    view |> element(button) |> render_click()

    assert has_element?(view, "#p0-api-definition-release-active-#{ctx.release.id}", "Active")
    refute has_element?(view, "#p0-api-definition-release-live-#{ctx.release.id}")
    refute has_element?(view, button)
  end

  test "the APIs tab says the Active version goes live with the next pipeline release", ctx do
    {:ok, _definition} =
      ApiDefinition.make_active(ctx.definition, "1.0.0",
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    {:ok, view, _html} = live(ctx.conn, "/pipelines?pipelines_tab=apis")
    render_async(view)

    line = "#pipelines-api-versions-#{ctx.definition.id}"
    assert has_element?(view, "#{line}-active", "1.0.0")
    assert has_element?(view, "#{line}-live", "—")
    assert has_element?(view, "#{line}-pending", "goes live with the next pipeline release")
  end
end
