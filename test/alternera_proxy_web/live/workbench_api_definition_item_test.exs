defmodule AlterneraProxyWeb.WorkbenchApiDefinitionItemTest do
  @moduledoc """
  An API definition as a Workbench tab (`Workbench.ApiDefinitionItem`): the
  drift report per operation (link kind, chain, facts, undocumented
  pipelines) and Create pipeline on a not-implemented operation; the
  document edited and saved, a document that is not JSON refused under the
  editor; Re-import showing the schemas no longer in the file; Settings
  saved; and the APIs tab's Edit opening it.

  As in `workbench_schema_item_test.exs`, the hook's events are pushed with
  `render_hook/3`.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions.Import
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxyWeb.Workbench.ApiDefinitionHistoryItem
  alias AlterneraProxyWeb.Workbench.ApiDefinitionItem
  alias AlterneraProxyWeb.WorkbenchLive

  @host "shop.example.com"

  @paths %{
    "/orders/{id}" => %{
      "get" => %{
        "operationId" => "Get order",
        "parameters" => [%{"name" => "id", "in" => "path", "required" => true}],
        "responses" => %{"200" => %{"description" => "An order"}}
      }
    },
    "/orders" => %{"post" => %{"operationId" => "createOrder", "responses" => %{}}}
  }

  @two_schemas """
  openapi: 3.1.0
  info:
    title: Orders
    version: "1"
  paths: {}
  components:
    schemas:
      Order:
        type: object
      Line:
        type: object
  """

  @one_schema """
  openapi: 3.1.0
  info:
    title: Orders
    version: "2"
  paths: {}
  components:
    schemas:
      Order:
        type: object
        required: [id]
  """

  setup %{conn: conn} do
    set_feature_flag(:workbench_enabled, true)
    raise_module_level(WorkbenchLive, :info)

    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    {:ok, definition} =
      ApiDefinition.create(
        %{
          tenant_id: tenant.id,
          name: "Shop",
          namespace: "shop",
          hosts: [@host],
          document: %{
            "openapi" => "3.1.0",
            "info" => %{"title" => "Shop", "version" => "1"},
            "paths" => @paths
          }
        },
        actor: user,
        tenant: tenant.id
      )

    {:ok, conn: log_in_user(conn, user), tenant: tenant, user: user, definition: definition}
  end

  defp mount_workbench(conn, key) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
    render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
    render_hook(view, "open", %{"item" => key})
    view
  end

  defp pipeline!(ctx, name, conditions, attrs \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          name: name,
          host_pattern: @host,
          priority: 100,
          conditions: conditions,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        attrs
      ),
      tenant: ctx.tenant.id,
      actor: ctx.user
    )
    |> Ash.create!(tenant: ctx.tenant.id)
  end

  defp method(m), do: %{"type" => "method", "operator" => "equals", "value" => m}
  defp template(t), do: %{"type" => "path", "operator" => "template", "pattern" => t}

  defp tab_keys(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#workbench-tabs [data-workbench-tab]")
    |> LazyHTML.attribute("data-workbench-tab")
  end

  defp select_view(view, tab),
    do: view |> element("#p0-api-definition-tabs button[phx-value-tab=#{tab}]") |> render_click()

  defp reload(ctx, definition),
    do: Ash.get!(ApiDefinition, definition.id, tenant: ctx.tenant.id, authorize?: false)

  # Operations are sorted by path, then method: POST /orders, GET /orders/{id}.
  @post 0
  @get 1

  test "the drift report shows each operation's link, chain and facts", ctx do
    endpoint = pipeline!(ctx, "Get order", [method("GET"), template("/orders/{id}")])
    stray = pipeline!(ctx, "Stray", [method("GET"), template("/stray")])

    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))

    assert has_element?(view, "#workbench-tab-0-select", "Shop")
    assert has_element?(view, "#p0-api-definition-drift-summary", "2 operations, 1 with drift")

    get = "#p0-api-definition-op-#{@get}"
    assert has_element?(view, ~s(#{get}[data-operation="GET /orders/{id}"]))
    assert has_element?(view, "#{get}-kind", "One-to-one")
    assert has_element?(view, "#{get}-drift", "In step")
    assert has_element?(view, "#{get}-pipeline-0", "Get order")
    assert has_element?(view, "#{get}-facts tr[data-fact=path_params]", "Same")
    assert has_element?(view, "#{get}-facts tr[data-fact=name]", "Same")
    refute has_element?(view, "#{get}-create-pipeline")

    post = "#p0-api-definition-op-#{@post}"
    assert has_element?(view, "#{post}-kind", "Not implemented")
    assert has_element?(view, "#{post}-drift", "Drift")
    assert has_element?(view, "#{post}-create-pipeline")

    assert has_element?(view, "#p0-api-definition-undocumented-#{stray.id}", "Stray")

    # A pipeline of a chain opens its editor.
    view |> element("#{get}-pipeline-0") |> render_click()
    assert "pipeline:#{endpoint.id}" in tab_keys(view)

    # Without release control there is no Live side.
    refute has_element?(view, "#p0-api-definition-side")
  end

  test "Create pipeline opens a new pipeline seeded for the operation", ctx do
    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))

    view |> element("#p0-api-definition-op-#{@post}-create-pipeline") |> render_click()

    assert [_definition, new] = tab_keys(view)
    assert new =~ ~r/^pipeline:new:/
    assert has_element?(view, "#p0-pipeline-editor-form")
    assert has_element?(view, "#p0-pipeline_host_pattern[value='#{@host}']")
  end

  test "Refresh reads the report again after a pipeline is added", ctx do
    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
    assert has_element?(view, "#p0-api-definition-op-#{@get}-kind", "Not implemented")

    pipeline!(ctx, "Get order", [method("GET"), template("/orders/{id}")])
    view |> element("#p0-api-definition-refresh") |> render_click()

    assert has_element?(view, "#p0-api-definition-op-#{@get}-kind", "One-to-one")
  end

  test "edits and saves the document; text that is not JSON is refused", ctx do
    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
    select_view(view, "document")

    assert has_element?(
             view,
             "[data-schema-fill] #p0-api-definition-document-text[data-language=json][data-fill=true]"
           )

    view
    |> form("#p0-api-definition-document-form", %{"document" => "{not json"})
    |> render_change()

    assert has_element?(view, "#wb-api-definition-unsaved")
    view |> element("#wb-api-definition-save") |> render_click()
    assert has_element?(view, "#p0-api-definition-document-form", "is not JSON")
    assert reload(ctx, ctx.definition).revision == 1

    document = %{
      "openapi" => "3.1.0",
      "info" => %{"title" => "Shop", "version" => "2"},
      "paths" => Map.take(@paths, ["/orders"])
    }

    view
    |> form("#p0-api-definition-document-form", %{"document" => Jason.encode!(document)})
    |> render_change()

    view |> element("#wb-api-definition-save") |> render_click()

    saved = reload(ctx, ctx.definition)
    assert saved.document == document
    assert saved.revision == 2
    refute has_element?(view, "#wb-api-definition-unsaved")
    select_view(view, "drift")
    assert has_element?(view, "#p0-api-definition-drift-summary", "1 operations")
  end

  test "a save made elsewhere since the tab opened is refused", ctx do
    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))

    {:ok, _elsewhere} =
      ApiDefinition.update(ctx.definition, %{description: "Saved elsewhere"},
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    select_view(view, "settings")

    view
    |> form("#p0-api-definition-settings-form", api_definition: %{description: "Mine"})
    |> render_change()

    view |> element("#wb-api-definition-save") |> render_click()
    assert has_element?(view, "#p0-api-definition-error", "saved elsewhere")
    assert reload(ctx, ctx.definition).description == "Saved elsewhere"
  end

  test "saves the settings: name, labels and hosts", ctx do
    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
    select_view(view, "settings")

    assert has_element?(view, "#p0-api-definition-hosts-mode-hosts[aria-checked=true]")

    view
    |> form("#p0-api-definition-settings-form", %{
      "api_definition" => %{"name" => "Shop API", "hosts" => "#{@host}\n*.shop.example.com"},
      "new_label" => %{"key" => "team", "value" => "shop"}
    })
    |> render_change()

    view |> element("#wb-api-definition-save") |> render_click()

    saved = reload(ctx, ctx.definition)
    assert saved.name == "Shop API"
    assert saved.hosts == [@host, "*.shop.example.com"]
    assert saved.labels == %{"team" => "shop"}
  end

  test "Re-import replaces the document and lists the schemas no longer in the file", ctx do
    {:ok, %{definition: definition}} =
      Import.run(
        ctx.tenant.id,
        ctx.user,
        @two_schemas,
        {:new, %{name: "Orders", namespace: "orders", hosts: ["orders.example.com"]}}
      )

    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, definition.id))
    select_view(view, "document")

    file =
      file_input(view, "#p0-api-definition-reimport-form", :openapi, [
        %{name: "orders.yaml", content: @one_schema, type: "application/yaml"}
      ])

    render_upload(file, "orders.yaml")
    view |> form("#p0-api-definition-reimport-form") |> render_submit()

    assert has_element?(view, "#p0-api-definition-reimport-summary-updated", "orders/Order")
    assert has_element?(view, "#p0-api-definition-reimport-summary-dropped", "orders/Line")

    assert has_element?(
             view,
             "#p0-api-definition-reimport-summary-dropped",
             "No longer in the file"
           )

    assert reload(ctx, definition).document["info"]["version"] == "2"
  end

  test "the footer has History, and the APIs tab's Edit opens the tab", ctx do
    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
    history = ApiDefinitionHistoryItem.key(ctx.tenant.id, ctx.definition.id)
    assert has_element?(view, ~s(#wb-api-definition-history[data-workbench-open="#{history}"]))

    {:ok, page, _html} = live(ctx.conn, ~p"/pipelines?pipelines_tab=apis")

    assert has_element?(
             page,
             ~s(#pipelines-api-history-#{ctx.definition.id}[data-workbench-open="#{history}"])
           )

    assert has_element?(page, "#pipelines-api-edit-#{ctx.definition.id}")
  end

  test "a reader sees the report without the buttons that write", ctx do
    reader = create_user()
    create_membership(reader, ctx.tenant, "log_viewer")

    view =
      mount_workbench(
        log_in_user(build_conn(), reader),
        ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id)
      )

    assert has_element?(view, "#p0-api-definition-op-#{@post}-kind", "Not implemented")
    refute has_element?(view, "#p0-api-definition-op-#{@post}-create-pipeline")
    refute has_element?(view, "#wb-api-definition-save")

    select_view(view, "document")
    assert has_element?(view, "#p0-api-definition-document-text[data-read-only=true]")
    refute has_element?(view, "#p0-api-definition-reimport-form")
  end
end
