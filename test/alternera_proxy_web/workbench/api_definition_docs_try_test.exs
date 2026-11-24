defmodule AlterneraProxyWeb.Workbench.ApiDefinitionDocsTryTest do
  @moduledoc """
  Try it out in an API definition's Docs sub-tab
  (`Workbench.ApiDefinitionItem`, `Components.ApiDocsPanel`, `Components.ApiDocsTry`): on for the roles
  that may replay, and a request refused before it is sent answers the
  hook with its reason. A request that goes out is `ReplayExecutor`'s, tested
  on its own.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions.Versions
  alias AlterneraProxyWeb.Workbench.ApiDefinitionItem
  alias AlterneraProxyWeb.WorkbenchLive

  @host "shop.example.com"
  @panel "#p0-api-definition-docs-panel"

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
          hosts: [@host],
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

  defp open_docs(conn, ctx) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
    render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})

    render_hook(view, "open", %{
      "item" => ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id)
    })

    view |> element("#p0-api-definition-tabs button[phx-value-tab=docs]") |> render_click()
    view
  end

  defp try_it(view, url) do
    view
    |> element(@panel)
    |> render_hook("api_docs_try", %{
      "ref" => "t1",
      "method" => "GET",
      "url" => url,
      "headers" => %{},
      "body" => nil
    })
  end

  test "a writer gets Try it out; a host not the definition's is refused", ctx do
    view = open_docs(ctx.conn, ctx)
    assert has_element?(view, ~s(#{@panel}[data-try="true"]))

    try_it(view, "https://elsewhere.example.com/orders")

    assert_push_event(view, "api_docs_try_result", %{
      ref: "t1",
      error: "elsewhere.example.com is not one of the definition's hosts"
    })
  end

  test "the Docs sub-tab keeps its version while another sub-tab is shown", ctx do
    {:ok, _release} =
      Versions.release(
        ctx.tenant.id,
        ctx.definition.id,
        "1.0.0",
        actor: ctx.user
      )

    view = open_docs(ctx.conn, ctx)

    view
    |> form("#p0-api-definition-docs-version-form", %{"version" => "1.0.0"})
    |> render_change()

    view |> element("#p0-api-definition-tabs button[phx-value-tab=schemas]") |> render_click()
    view |> element("#p0-api-definition-tabs button[phx-value-tab=docs]") |> render_click()

    assert has_element?(view, ~s(#{@panel}[data-version="1.0.0"]))
  end

  test "a reader has no Try it out, and a Try pushed anyway is refused", ctx do
    reader = create_user()
    create_membership(reader, ctx.tenant, "log_viewer")
    view = open_docs(log_in_user(build_conn(), reader), ctx)

    assert has_element?(view, ~s(#{@panel}[data-try="false"]))

    try_it(view, "https://#{@host}/orders")

    assert_push_event(view, "api_docs_try_result", %{ref: "t1", error: error})
    assert error =~ "permission"
  end
end
