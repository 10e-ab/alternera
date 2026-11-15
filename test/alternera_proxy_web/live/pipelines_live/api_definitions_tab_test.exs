defmodule AlterneraProxyWeb.PipelinesLive.ApiDefinitionsTabTest do
  @moduledoc """
  The APIs tab of the Pipelines page (`/pipelines?pipelines_tab=apis`,
  `PipelinesLive.ApiDefinitionsTab`): the list with each definition's
  hosts, operations and revision; New, Import (an uploaded OpenAPI file)
  and Generate (from the pipelines) in the dialog; a refused save shown
  under its field; Delete; a reader's list without the writing buttons;
  and a write elsewhere reaching the list.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ReverseProxyTestHelpers, only: [create_reverse_site!: 2]

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Schema
  alias AlterneraProxyWeb.PipelinesLive.ApiDefinitionForm

  @tab_path "/pipelines?pipelines_tab=apis"
  @host "shop.example.com"

  @openapi """
  openapi: 3.0.3
  info:
    title: Orders
    version: "1.0"
  paths:
    /orders/{id}:
      get:
        operationId: getOrder
        parameters:
          - name: id
            in: path
            required: true
            schema:
              type: string
        responses:
          "200":
            description: An order
            content:
              application/json:
                schema:
                  $ref: "#/components/schemas/Order"
  components:
    schemas:
      Order:
        type: object
        properties:
          id:
            type: string
  """

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    {:ok, conn: log_in_user(conn, user), tenant: tenant, user: user}
  end

  defp definition!(ctx, attrs \\ %{}) do
    {:ok, definition} =
      %{
        tenant_id: ctx.tenant.id,
        name: "Shop",
        namespace: "shop",
        hosts: [@host],
        document: %{
          "openapi" => "3.1.0",
          "info" => %{"title" => "Shop", "version" => "1"},
          "paths" => %{
            "/orders" => %{"get" => %{"responses" => %{}}, "post" => %{"responses" => %{}}}
          }
        }
      }
      |> Map.merge(attrs)
      |> ApiDefinition.create(actor: ctx.user, tenant: ctx.tenant.id)

    definition
  end

  defp by_name(ctx, name),
    do: ApiDefinition.get_by_name(ctx.tenant.id, name, actor: ctx.user, tenant: ctx.tenant.id)

  defp open_dialog(view, kind) do
    view |> element("#pipelines-apis-#{kind}") |> render_click()
    assert has_element?(view, "#pipelines-apis-dialog-form")
  end

  defp use_hosts(view) do
    view |> element("#api-definition-hosts-mode-hosts") |> render_click()
    assert has_element?(view, "#api-definition-hosts")
  end

  test "is a tab of the Pipelines page, with its help link and an empty state", ctx do
    {:ok, view, _html} = live(ctx.conn, @tab_path)

    assert has_element?(view, "#pipelines-tabs [phx-value-tab=apis]")
    assert has_element?(view, "#pipelines-apis-tab a[data-help-topic=pipeline_apis]")
    assert has_element?(view, "#pipelines-apis-empty")
    assert has_element?(view, "#pipelines-apis-new")
    assert has_element?(view, "#pipelines-apis-import")
    assert has_element?(view, "#pipelines-apis-generate")
  end

  test "lists a definition with its hosts, operations and revision", ctx do
    definition = definition!(ctx, %{description: "The shop", labels: %{"team" => "shop"}})
    {:ok, view, _html} = live(ctx.conn, @tab_path)

    assert has_element?(view, "#pipelines-api-#{definition.id}", "Shop")
    assert has_element?(view, "#pipelines-api-#{definition.id}", "The shop")
    assert has_element?(view, "#pipelines-api-hosts-#{definition.id}", @host)
    assert has_element?(view, "#pipelines-api-operations-#{definition.id}", "2")
    assert has_element?(view, "#pipelines-api-revision-#{definition.id}", "1")
    assert has_element?(view, "#pipelines-api-labels-#{definition.id}", "shop")
  end

  test "New creates a definition with an empty document", ctx do
    {:ok, view, _html} = live(ctx.conn, @tab_path)
    open_dialog(view, "new")
    use_hosts(view)

    view
    |> form("#pipelines-apis-dialog-form",
      api_definition: %{name: "Billing", namespace: "billing", hosts: "billing.example.com"}
    )
    |> render_submit()

    assert {:ok, %ApiDefinition{} = definition} = by_name(ctx, "Billing")
    assert definition.hosts == ["billing.example.com"]
    assert definition.document["info"]["title"] == "Billing"
    assert definition.document["paths"] == %{}
    assert has_element?(view, "#pipelines-api-#{definition.id}")
    refute has_element?(view, "#pipelines-apis-dialog-form")
  end

  test "New with a reverse site follows the site's hostnames", ctx do
    hostname = "apis-#{System.unique_integer([:positive])}.example.com"

    site =
      create_reverse_site!(ctx.tenant, name: "Storefront", hostname: hostname, answer_only: true)

    {:ok, view, _html} = live(ctx.conn, @tab_path)
    open_dialog(view, "new")
    assert has_element?(view, "#api-definition-hosts-mode-site[aria-checked=true]")

    view
    |> form("#pipelines-apis-dialog-form",
      api_definition: %{name: "Store", namespace: "store", reverse_site_id: site.id}
    )
    |> render_change()

    assert has_element?(view, "#api-definition-site-hostnames", hostname)

    view |> form("#pipelines-apis-dialog-form") |> render_submit()

    assert {:ok, %ApiDefinition{} = definition} = by_name(ctx, "Store")
    assert definition.reverse_site_id == site.id
    assert definition.hosts == []
    assert has_element?(view, "#pipelines-api-hosts-#{definition.id}", "site Storefront")
  end

  test "a refused save shows under its field and keeps the dialog", ctx do
    {:ok, view, _html} = live(ctx.conn, @tab_path)
    open_dialog(view, "new")
    use_hosts(view)

    view
    |> form("#pipelines-apis-dialog-form",
      api_definition: %{name: "Billing", namespace: "not a name", hosts: "billing.example.com"}
    )
    |> render_submit()

    assert has_element?(view, "#pipelines-apis-dialog-form", "use letters, digits")
    assert {:ok, nil} = by_name(ctx, "Billing")
  end

  test "Import reads an uploaded OpenAPI file into a new definition", ctx do
    {:ok, view, _html} = live(ctx.conn, @tab_path)
    open_dialog(view, "import")
    use_hosts(view)

    file =
      file_input(view, "#pipelines-apis-dialog-form", :openapi, [
        %{name: "orders.yaml", content: @openapi, type: "application/yaml"}
      ])

    assert render_upload(file, "orders.yaml") =~ "orders.yaml"

    view
    |> form("#pipelines-apis-dialog-form",
      api_definition: %{name: "Orders", namespace: "orders", hosts: "orders.example.com"}
    )
    |> render_submit()

    assert {:ok, %ApiDefinition{} = definition} = by_name(ctx, "Orders")
    assert definition.document["openapi"] == "3.1.0"

    assert {:ok, %Schema{}} =
             Schema.get_by_name(ctx.tenant.id, "orders/Order",
               actor: ctx.user,
               tenant: ctx.tenant.id
             )

    assert has_element?(view, "#pipelines-apis-import-summary-converted")
    assert has_element?(view, "#pipelines-apis-import-summary-created", "orders/Order")
    assert has_element?(view, "#pipelines-api-operations-#{definition.id}", "1")
  end

  test "the import summary names the parts written without their comments" do
    result = %{
      version: :v31,
      created: ["orders/Order"],
      updated: [],
      unchanged: [],
      dropped: [],
      rewritten: ["document", "orders/Order"]
    }

    html = render_component(&ApiDefinitionForm.import_summary/1, id: "summary", result: result)
    rewritten = html |> LazyHTML.from_fragment() |> LazyHTML.query("#summary-rewritten")
    assert LazyHTML.text(rewritten) =~ "Written without their comments"
    assert LazyHTML.text(rewritten) =~ "document, orders/Order"
    assert ApiDefinitionForm.import_result_kind(result) == :warning

    clean = %{result | rewritten: []}
    html = render_component(&ApiDefinitionForm.import_summary/1, id: "summary", result: clean)

    assert html
           |> LazyHTML.from_fragment()
           |> LazyHTML.query("#summary-rewritten")
           |> Enum.empty?()

    assert ApiDefinitionForm.import_result_kind(clean) == :success
    assert ApiDefinitionForm.import_result_kind(%{clean | dropped: ["orders/Line"]}) == :warning
  end

  test "Import without a file says so", ctx do
    {:ok, view, _html} = live(ctx.conn, @tab_path)
    open_dialog(view, "import")
    use_hosts(view)

    view
    |> form("#pipelines-apis-dialog-form",
      api_definition: %{name: "Orders", namespace: "orders", hosts: "orders.example.com"}
    )
    |> render_submit()

    assert has_element?(view, "#api-definition-form-error", "Choose an OpenAPI file")
    assert {:ok, nil} = by_name(ctx, "Orders")
  end

  test "Generate writes a document from the pipelines under the hosts", ctx do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: ctx.tenant.id,
        name: "Get order",
        host_pattern: @host,
        priority: 100,
        conditions: [
          %{"type" => "method", "operator" => "equals", "value" => "GET"},
          %{"type" => "path", "operator" => "template", "pattern" => "/orders/{id}"}
        ],
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      tenant: ctx.tenant.id,
      actor: ctx.user
    )
    |> Ash.create!(tenant: ctx.tenant.id)

    {:ok, view, _html} = live(ctx.conn, @tab_path)
    open_dialog(view, "generate")
    use_hosts(view)
    assert has_element?(view, "#pipelines-apis-generate-title")

    view
    |> form("#pipelines-apis-dialog-form",
      api_definition: %{name: "Shop", namespace: "shop", hosts: @host, title: "Shop API"}
    )
    |> render_submit()

    assert {:ok, %ApiDefinition{} = definition} = by_name(ctx, "Shop")
    assert definition.document["info"]["title"] == "Shop API"

    assert get_in(definition.document, ["paths", "/orders/{id}", "get", "operationId"]) ==
             "Get order"

    assert has_element?(view, "#pipelines-apis-generate-result", "1 operation")
  end

  test "Delete removes a definition", ctx do
    definition = definition!(ctx)
    {:ok, view, _html} = live(ctx.conn, @tab_path)

    view |> element("#pipelines-api-delete-#{definition.id}") |> render_click()

    assert {:ok, nil} = by_name(ctx, "Shop")
    refute has_element?(view, "#pipelines-api-#{definition.id}")
    assert has_element?(view, "#pipelines-apis-empty")
  end

  test "a reader sees the list without the buttons that write", ctx do
    definition = definition!(ctx)
    reader = create_user()
    create_membership(reader, ctx.tenant, "log_viewer")

    reader =
      Ash.update!(reader, %{current_tenant_id: ctx.tenant.id},
        action: :set_current_tenant,
        authorize?: false
      )

    {:ok, view, _html} = live(log_in_user(build_conn(), reader), @tab_path)

    assert has_element?(view, "#pipelines-api-#{definition.id}")
    refute has_element?(view, "#pipelines-apis-new")
    refute has_element?(view, "#pipelines-apis-import")
    refute has_element?(view, "#pipelines-api-delete-#{definition.id}")
    refute has_element?(view, "#pipelines-api-edit-#{definition.id}")
  end

  test "a definition saved elsewhere reaches the list", ctx do
    {:ok, view, _html} = live(ctx.conn, @tab_path)
    assert has_element?(view, "#pipelines-apis-empty")

    definition = definition!(ctx)

    # The broadcast after the write reaches the page, which reloads the tab.
    _ = render(view)
    assert has_element?(view, "#pipelines-api-#{definition.id}")
  end
end
