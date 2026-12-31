defmodule AlterneraWeb.PipelinesLive.ApiDocsLiveTest do
  @moduledoc """
  An API definition's docs outside its editor: the Docs page
  (`PipelinesLive.ApiDocsLive`), the Workbench Docs tab
  (`Workbench.ApiDocsItem`) and the links to them from the APIs tab's
  opened row. The docs themselves are the panel's
  (`Components.ApiDocsPanel`), drawn in the browser.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]

  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.ApiDefinitions.Versions
  alias AlterneraWeb.PipelinesLive.ApiDocsLive
  alias AlterneraWeb.Workbench.ApiDefinitionItem
  alias AlterneraWeb.Workbench.ApiDocsItem
  alias AlterneraWeb.WorkbenchLive

  setup %{conn: conn} do
    raise_module_level(ApiDocsLive, :error)
    raise_module_level(WorkbenchLive, :info)

    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    {:ok, definition} =
      ApiDefinition.create(
        %{
          tenant_id: tenant.id,
          name: "Shop",
          namespace: "shop",
          hosts: ["shop.example.com"],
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

  describe "the Docs page" do
    test "shows the definition's docs panel, Try it out for a writer", ctx do
      {:ok, view, _html} = live(ctx.conn, ApiDocsLive.path(ctx.definition.id))

      assert has_element?(view, "#api-docs-page-title", "Shop")
      assert has_element?(view, ~s(#api-docs-page-panel[phx-hook="ApiDocs"][data-try="true"]))
      assert has_element?(view, ~s(#api-docs-page-panel[data-operation=""]))
      assert has_element?(view, "#api-docs-page-version option", "Saved definition (draft)")

      key = "api-docs:#{ctx.tenant.id}:#{ctx.definition.id}?version="
      button = "#api-docs-page-open-in-workbench[data-workbench-choose]"
      assert has_element?(view, "#{button}[data-workbench-open='#{key}']")
    end

    test "Open in Workbench opens the version picked on the page", ctx do
      {:ok, _release} =
        Versions.release(ctx.tenant.id, ctx.definition.id, "1.0.0", actor: ctx.user)

      {:ok, view, _html} = live(ctx.conn, ApiDocsLive.path(ctx.definition.id))
      view |> form("#api-docs-page-version-form", %{"version" => "1.0.0"}) |> render_change()
      assert has_element?(view, ~s(#api-docs-page-panel[data-version="1.0.0"]))

      key = ApiDocsItem.key(ctx.tenant.id, ctx.definition.id, nil, version: "1.0.0")
      assert has_element?(view, "#api-docs-page-open-in-workbench[data-workbench-open='#{key}']")

      tab = open_workbench(ctx.conn, key)
      assert has_element?(tab, ~s(#p0-api-docs-panel[data-version="1.0.0"]))

      # Asked for from a page on the saved definition, the open tab moves there;
      # a link that names no version leaves it.
      docs = &ApiDocsItem.key(ctx.tenant.id, ctx.definition.id, "GET /orders", &1)
      render_hook(tab, "open", %{"item" => docs.(version: nil)})
      assert has_element?(tab, ~s(#p0-api-docs-panel[data-version=""]))
      render_hook(tab, "open", %{"item" => docs.(version: "1.0.0")})
      render_hook(tab, "open", %{"item" => docs.([])})
      assert has_element?(tab, ~s(#p0-api-docs-panel[data-version="1.0.0"]))

      # Not a release: the saved definition.
      render_hook(tab, "open", %{"item" => docs.(version: "9.9.9")})
      assert has_element?(tab, ~s(#p0-api-docs-panel[data-version=""]))
    end

    test "opens at the operation in its address, and a patch moves there", ctx do
      path = ApiDocsLive.path(ctx.definition.id, ctx.tenant.id, "GET /orders")
      {:ok, view, _html} = live(ctx.conn, path)
      assert has_element?(view, ~s(#api-docs-page-panel[data-operation="GET /orders"]))

      render_patch(view, ApiDocsLive.path(ctx.definition.id, ctx.tenant.id, "POST /orders"))
      assert has_element?(view, ~s(#api-docs-page-panel[data-operation="POST /orders"]))

      # Not an operation: the top of the docs.
      render_patch(view, "/pipelines/apis/#{ctx.definition.id}/docs?operation=nonsense")
      assert has_element?(view, ~s(#api-docs-page-panel[data-operation=""]))
    end

    test "a reader reads the docs without Try it out", ctx do
      reader = create_user()
      create_membership(reader, ctx.tenant, "log_viewer")

      {:ok, view, _html} =
        live(
          log_in_user(build_conn(), reader),
          ApiDocsLive.path(ctx.definition.id, ctx.tenant.id)
        )

      assert has_element?(view, ~s(#api-docs-page-panel[data-try="false"]))
    end

    test "a definition that is not there sends back to the APIs tab", ctx do
      assert {:error, {:live_redirect, %{to: "/pipelines?pipelines_tab=apis"}}} =
               live(ctx.conn, ApiDocsLive.path(Ecto.UUID.generate()))

      assert {:error, {:live_redirect, %{to: "/pipelines?pipelines_tab=apis"}}} =
               live(ctx.conn, "/pipelines/apis/not-an-id/docs")
    end

    test "follows a save made elsewhere, and leaves when the definition goes", ctx do
      {:ok, view, _html} = live(ctx.conn, ApiDocsLive.path(ctx.definition.id))
      revision = ctx.definition.revision
      assert has_element?(view, ~s(#api-docs-page-panel[data-revision="#{revision}"]))

      ctx.definition
      |> Ash.Changeset.for_update(:update, %{name: "Shop API"},
        actor: ctx.user,
        tenant: ctx.tenant.id
      )
      |> Ash.update!()

      send(view.pid, {:api_definitions_changed, ctx.tenant.id})
      assert has_element?(view, "#api-docs-page-title", "Shop API")

      Ash.destroy!(ctx.definition, actor: ctx.user, tenant: ctx.tenant.id)
      send(view.pid, {:api_definitions_changed, ctx.tenant.id})
      assert_redirect(view, "/pipelines?pipelines_tab=apis")
    end
  end

  describe "the Workbench Docs tab" do
    defp open_workbench(conn, key) do
      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
      render_hook(view, "open", %{"item" => key})
      view
    end

    test "shows the panel; asked at another operation, the same tab moves there", ctx do
      view = open_workbench(ctx.conn, ApiDocsItem.key(ctx.tenant.id, ctx.definition.id))

      assert has_element?(view, ~s(#p0-api-docs-panel[data-operation=""][data-try="true"]))
      assert has_element?(view, "#workbench-api-docs-edit")

      render_hook(view, "open", %{
        "item" => ApiDocsItem.key(ctx.tenant.id, ctx.definition.id, "GET /orders")
      })

      assert has_element?(view, ~s(#p0-api-docs-panel[data-operation="GET /orders"]))

      assert [_one] =
               view
               |> render()
               |> LazyHTML.from_fragment()
               |> LazyHTML.query("#p0-api-docs-panel")
               |> Enum.to_list()
    end

    test "the version picked is kept while another tab is selected", ctx do
      {:ok, _release} =
        Versions.release(ctx.tenant.id, ctx.definition.id, "1.0.0", actor: ctx.user)

      docs = ApiDocsItem.key(ctx.tenant.id, ctx.definition.id)
      view = open_workbench(ctx.conn, docs)

      view
      |> form("#p0-api-docs-version-form", %{"version" => "1.0.0"})
      |> render_change()

      assert has_element?(view, ~s(#p0-api-docs-panel[data-version="1.0.0"]))

      # Another tab, then back: the panel is drawn again, on 1.0.0.
      render_hook(view, "open", %{
        "item" => ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id)
      })

      refute has_element?(view, "#p0-api-docs-panel")
      render_hook(view, "open", %{"item" => docs})

      assert has_element?(view, ~s(#p0-api-docs-panel[data-version="1.0.0"]))
    end

    test "a reader gets no Edit", ctx do
      reader = create_user()
      create_membership(reader, ctx.tenant, "log_viewer")

      view =
        open_workbench(
          log_in_user(build_conn(), reader),
          ApiDocsItem.key(ctx.tenant.id, ctx.definition.id)
        )

      assert has_element?(view, "#p0-api-docs-panel")
      refute has_element?(view, "#workbench-api-docs-edit")
    end

    test "a key that names no definition opens nothing" do
      refute ApiDocsItem.valid_id?("not:ids")

      assert ApiDocsItem.valid_id?(
               "#{Ecto.UUID.generate()}:#{Ecto.UUID.generate()}?operation=GET%20%2Fx"
             )
    end
  end
end
