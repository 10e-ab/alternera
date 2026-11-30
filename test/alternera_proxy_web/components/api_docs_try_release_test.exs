defmodule AlterneraProxyWeb.Components.ApiDocsTryReleaseTest do
  @moduledoc """
  Try it out in the API docs under release control
  (`Components.ApiDocsTry`, `Components.ApiDocsPanel`): it goes as a
  release preview, as a Replay sent from a pipeline does, unless the
  reader turns that off, and the panel says what it runs.
  """

  # async: false — release control is read from SettingsCache by the LiveView
  # process, which only the shared cache reaches.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxyWeb.Components.ApiDocsTry
  alias AlterneraProxyWeb.PipelinesLive.ApiDocsLive

  @params %{"method" => "GET", "url" => "https://shop.example.com/orders", "headers" => %{}}
  @hosts ["shop.example.com"]

  setup %{conn: conn} do
    raise_module_level(ApiDocsLive, :error)
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    {:ok, definition} =
      ApiDefinition.create(
        %{
          tenant_id: tenant.id,
          name: "Shop",
          namespace: "shop",
          hosts: @hosts,
          source: """
          openapi: 3.1.0
          info: {title: Shop, version: "1"}
          paths:
            /orders:
              get:
                responses:
                  "200": {description: ok}
          """
        },
        actor: user,
        tenant: tenant.id
      )

    {:ok, conn: log_in_user(conn, user), user: user, tenant: tenant, definition: definition}
  end

  test "without release control a Try carries no preview pass", ctx do
    assert {:ok, attrs} = ApiDocsTry.request(@params, @hosts, ctx.tenant.id)
    refute Map.has_key?(attrs, :release_pass)
    assert ApiDocsTry.runs_what(ctx.tenant.id, true) == "Try it out runs the saved pipelines."
  end

  test "under release control a Try is a preview unless turned off", ctx do
    {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)

    assert {:ok, %{release_pass: pass}} = ApiDocsTry.request(@params, @hosts, ctx.tenant.id)
    assert is_binary(pass)
    assert ApiDocsTry.runs_what(ctx.tenant.id, true) == "Try it out runs the saved pipelines."

    assert {:ok, attrs} = ApiDocsTry.request(@params, @hosts, ctx.tenant.id, false)
    refute Map.has_key?(attrs, :release_pass)
    assert ApiDocsTry.runs_what(ctx.tenant.id, false) == "Try it out runs what is live."
  end

  test "the panel offers the choice under release control and says what runs", ctx do
    {:ok, view, _html} = live(ctx.conn, ApiDocsLive.path(ctx.definition.id))
    refute has_element?(view, "#api-docs-page-release-preview")
    assert has_element?(view, "#api-docs-page-try-note", "runs the saved pipelines")

    {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)
    {:ok, view, _html} = live(ctx.conn, ApiDocsLive.path(ctx.definition.id))

    assert has_element?(view, "#api-docs-page-release-preview[checked]")
    assert has_element?(view, "#api-docs-page-try-note", "runs the saved pipelines")

    view
    |> form("#api-docs-page-release-preview-form")
    |> render_change(%{"release_preview" => "false"})

    refute has_element?(view, "#api-docs-page-release-preview[checked]")
    assert has_element?(view, "#api-docs-page-try-note", "runs what is live")
  end
end
