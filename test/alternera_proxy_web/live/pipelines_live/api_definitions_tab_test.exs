defmodule AlterneraProxyWeb.PipelinesLive.ApiDefinitionsTabTest do
  @moduledoc """
  The APIs tab of the Pipelines page (`/pipelines?pipelines_tab=apis`,
  `PipelinesLive.ApiDefinitionsTab`): the list with each definition's
  hosts, operations, examples and revision; New, Import (an uploaded OpenAPI file)
  and Generate (from the pipelines) in the dialog; a refused save shown
  under its field; Delete; a reader's list without the writing buttons;
  and a write elsewhere reaching the list.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ReverseProxyTestHelpers, only: [create_reverse_site!: 2]

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiExample
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Schema
  alias AlterneraProxyWeb.PipelinesLive.ApiDefinitionForm
  alias AlterneraProxyWeb.Workbench.ApiDefinitionItem
  alias AlterneraProxyWeb.WorkbenchLive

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

  # New is a menu (API, Schema library); Import and Generate are buttons.
  defp open_dialog(view, "new"), do: open_dialog(view, "new-api")

  defp open_dialog(view, kind) do
    view |> element("#pipelines-apis-#{kind}") |> render_click()
    assert has_element?(view, "#pipelines-apis-dialog-form")
  end

  defp change(view, params, target) do
    view
    |> form("#pipelines-apis-dialog-form")
    |> render_change(Map.put(%{api_definition: params}, :_target, ["api_definition", target]))
  end

  defp namespace_value(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#api-definition-namespace")
    |> LazyHTML.attribute("value")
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
    # From traffic opens its result in the Workbench, off here.
    refute has_element?(view, "#pipelines-apis-traffic")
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

  test "counts each definition's examples; one added elsewhere reaches the count", ctx do
    counted = definition!(ctx)
    none = definition!(ctx, %{name: "Other", namespace: "other", hosts: ["other.example.com"]})

    example! = fn key ->
      {:ok, _example} =
        ApiExample.create(
          %{
            tenant_id: ctx.tenant.id,
            api_definition_id: counted.id,
            operation: "GET /orders",
            key: key,
            source: "summary: #{key}\n"
          },
          actor: ctx.user,
          tenant: ctx.tenant.id
        )
    end

    example!.("all")
    {:ok, view, _html} = live(ctx.conn, @tab_path)

    assert has_element?(view, "#pipelines-api-examples-#{counted.id}", "1")
    assert has_element?(view, "#pipelines-api-examples-#{none.id}", "0")

    example!.("empty")
    send(view.pid, {:api_definitions_changed, ctx.tenant.id})
    # The test's own call after its send is ordered behind it; the
    # `send_update` the handler queues then runs before the next render,
    # which goes through the client proxy and could overtake the send.
    _state = :sys.get_state(view.pid)
    assert has_element?(view, "#pipelines-api-examples-#{counted.id}", "2")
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

  test "From traffic with nothing recorded says so and creates nothing", ctx do
    set_feature_flag(:workbench_enabled, true)
    {:ok, view, _html} = live(ctx.conn, @tab_path)
    open_dialog(view, "traffic")
    assert has_element?(view, "#pipelines-apis-traffic-note", "last 7 days")
    use_hosts(view)

    view
    |> form("#pipelines-apis-dialog-form",
      api_definition: %{name: "Shop", namespace: "shop", hosts: @host}
    )
    |> render_submit()

    # The traffic is read in a task.
    render_async(view)

    assert has_element?(view, "#pipelines-apis-dialog-form", "No request to these hosts")
    assert {:ok, nil} = by_name(ctx, "Shop")
  end

  test "From traffic creates the definition empty; the editor gets the inferred text", ctx do
    set_feature_flag(:workbench_enabled, true)

    AlterneraProxy.ListFixtures.create_http_exchange(ctx.tenant, %{
      url: "https://#{@host}/orders/42",
      response_text_body: ~s({"id": 42}),
      response_storage_type: :inline_text
    })

    {:ok, view, _html} = live(ctx.conn, @tab_path)
    open_dialog(view, "traffic")
    use_hosts(view)

    view
    |> form("#pipelines-apis-dialog-form",
      api_definition: %{name: "Shop", namespace: "shop", hosts: @host}
    )
    |> render_submit()

    # The traffic is read in a task.
    render_async(view)

    # Created with an empty document: the inferred one is the editor's
    # unsaved change, saved only by the user.
    assert {:ok, %ApiDefinition{} = definition} = by_name(ctx, "Shop")
    assert definition.document["paths"] in [nil, %{}]
  end

  test "Delete removes a definition", ctx do
    definition = definition!(ctx)
    {:ok, view, _html} = live(ctx.conn, @tab_path)

    # Delete is in the row's details, as a test's is.
    view |> element(~s(#row-#{definition.id} .main-row-content)) |> render_click()
    assert has_element?(view, "#pipelines-api-details-#{definition.id}")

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

    # Opened, the details still offer nothing that writes.
    view |> element(~s(#row-#{definition.id} .main-row-content)) |> render_click()
    assert has_element?(view, "#pipelines-api-details-#{definition.id}")
    refute has_element?(view, "#pipelines-api-delete-#{definition.id}")
    refute has_element?(view, "#pipelines-api-details-edit-#{definition.id}")
  end

  test "the table sorts by a column and opens a row's details", ctx do
    shop = definition!(ctx)

    {:ok, _orders} =
      ApiDefinition.create(
        %{
          tenant_id: ctx.tenant.id,
          name: "Accounts",
          namespace: "accounts",
          hosts: ["accounts.example.com"],
          source: "openapi: 3.1.0\ninfo: {title: Accounts, version: '1'}\npaths: {}\n"
        },
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    {:ok, view, _html} = live(ctx.conn, @tab_path)
    assert row_names(view) == ["Accounts", "Shop"]

    # Name again: descending.
    view
    |> element(~s([data-table-id="pipelines-apis-table"] [phx-value-field=name]))
    |> render_click()

    assert row_names(view) == ["Shop", "Accounts"]

    view |> element(~s(#row-#{shop.id} .main-row-content)) |> render_click()
    assert has_element?(view, "#pipelines-api-details-#{shop.id}", shop.id)
    assert has_element?(view, "#pipelines-api-delete-#{shop.id}")
  end

  defp row_names(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s([id^="row-"] [id^="pipelines-api-"][class~="min-w-0"] span.truncate))
    |> Enum.map(&LazyHTML.text/1)
  end

  describe "the New menu" do
    test "offers an API and a schema library, each opening the dialog as that kind", ctx do
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      assert has_element?(view, "#pipelines-apis-new-menu #pipelines-apis-new", "New")
      assert has_element?(view, "#pipelines-apis-new-menu-items #pipelines-apis-new-api", "API")

      assert has_element?(
               view,
               "#pipelines-apis-new-menu-items #pipelines-apis-new-library",
               "Schema library"
             )

      open_dialog(view, "new-api")
      assert has_element?(view, "#pipelines-apis-dialog-kind-api[aria-checked=true]")
      assert has_element?(view, "#pipelines-apis-dialog", "New API definition")
      assert has_element?(view, "#api-definition-hosts-field")
      assert has_element?(view, "#api-definition-base-path-field")

      view |> element("#pipelines-apis-dialog-cancel") |> render_click()
      open_dialog(view, "new-library")
      assert has_element?(view, "#pipelines-apis-dialog-kind-library[aria-checked=true]")
      assert has_element?(view, "#pipelines-apis-dialog", "New schema library")
      refute has_element?(view, "#api-definition-hosts-field")
      refute has_element?(view, "#api-definition-base-path-field")
      assert has_element?(view, "#api-definition-library-namespace-help", "registry:common/")
    end

    test "Import and Generate have no kind control", ctx do
      {:ok, view, _html} = live(ctx.conn, @tab_path)
      open_dialog(view, "import")
      refute has_element?(view, "#pipelines-apis-dialog-kind")
      assert has_element?(view, "#api-definition-hosts-field")
    end
  end

  describe "a schema library" do
    setup do
      set_feature_flag(:workbench_enabled, true)
      :ok
    end

    test "is created with a name, a namespace and a description, and opens on its schemas",
         ctx do
      {:ok, view, _html} = live(ctx.conn, @tab_path)
      open_dialog(view, "new-library")

      view
      |> form("#pipelines-apis-dialog-form",
        api_definition: %{name: "Common", namespace: "common", description: "Shared"}
      )
      |> render_submit()

      assert {:ok, %ApiDefinition{} = definition} = by_name(ctx, "Common")
      assert definition.namespace == "common"
      assert definition.description == "Shared"
      assert definition.hosts == []
      assert definition.reverse_site_id == nil
      assert definition.base_path == nil
      assert definition.document["paths"] == %{}
      refute has_element?(view, "#pipelines-apis-dialog-form")
      assert has_element?(view, "#pipelines-api-library-#{definition.id}", "Library")

      key = ApiDefinitionItem.key(ctx.tenant.id, definition.id)
      assert_push_event(view, "workbench:open", %{item: ^key})

      {:ok, workbench, _html} = live_isolated(ctx.conn, WorkbenchLive, session: %{})

      render_hook(workbench, "init", %{
        "url" => "http://localhost/pipelines",
        "stored" => nil
      })

      render_hook(workbench, "open", %{"item" => key})
      assert has_element?(workbench, "#p0-api-definition-schemas")
      refute has_element?(workbench, "#p0-api-definition-drift")
    end

    test "switching from API drops the hosts and base path typed before", ctx do
      hostname = "lib-#{System.unique_integer([:positive])}.example.com"
      site = create_reverse_site!(ctx.tenant, name: "Lib", hostname: hostname, answer_only: true)

      {:ok, view, _html} = live(ctx.conn, @tab_path)
      open_dialog(view, "new-api")

      change(view, %{name: "Common", reverse_site_id: site.id, base_path: "/v1"}, "name")
      use_hosts(view)
      change(view, %{hosts: "common.example.com"}, "hosts")

      view |> element("#pipelines-apis-dialog-kind-library") |> render_click()
      assert has_element?(view, "#pipelines-apis-dialog", "New schema library")
      refute has_element?(view, "#api-definition-hosts")
      refute has_element?(view, "#api-definition-base-path")

      # Back to API and again to the library: the API's fields keep what
      # was typed.
      view |> element("#pipelines-apis-dialog-kind-api") |> render_click()
      assert has_element?(view, "#api-definition-hosts", "common.example.com")
      view |> element("#pipelines-apis-dialog-kind-library") |> render_click()

      view |> form("#pipelines-apis-dialog-form") |> render_submit()

      assert {:ok, %ApiDefinition{} = definition} = by_name(ctx, "Common")
      assert definition.namespace == "common"
      assert definition.hosts == []
      assert definition.reverse_site_id == nil
      assert definition.base_path == nil
      assert has_element?(view, "#pipelines-api-schemas-only-#{definition.id}", "schemas only")
      assert has_element?(view, "#pipelines-api-library-#{definition.id}", "Library")
    end
  end

  describe "the namespace suggested from the name" do
    test "follows the name until the namespace is edited", ctx do
      {:ok, view, _html} = live(ctx.conn, @tab_path)
      open_dialog(view, "new-api")

      change(view, %{name: "Orders API"}, "name")
      assert namespace_value(view) == ["orders"]

      change(view, %{name: "Translate SAPI"}, "name")
      assert namespace_value(view) == ["translate-sapi"]

      # A library keeps an "API" word: the kind switch suggests again.
      view |> element("#pipelines-apis-dialog-kind-library") |> render_click()
      change(view, %{name: "Common API"}, "name")
      assert namespace_value(view) == ["common-api"]
      assert has_element?(view, "#api-definition-library-namespace-help", "registry:common-api/")

      change(view, %{namespace: "shared"}, "namespace")
      change(view, %{name: "Common"}, "name")
      assert namespace_value(view) == ["shared"]

      view |> element("#pipelines-apis-dialog-kind-api") |> render_click()
      assert namespace_value(view) == ["shared"]
    end

    test "is a slug of the name" do
      assert ApiDefinitionForm.suggest_namespace("Orders API", :api) == "orders"
      assert ApiDefinitionForm.suggest_namespace("orders-api", :api) == "orders"
      assert ApiDefinitionForm.suggest_namespace("Common", :library) == "common"
      assert ApiDefinitionForm.suggest_namespace("Common API", :library) == "common-api"
      assert ApiDefinitionForm.suggest_namespace("Translate SAPI", :api) == "translate-sapi"
      assert ApiDefinitionForm.suggest_namespace("  Café & Bar / v2.1  ", :api) == "cafe-bar-v2.1"
      assert ApiDefinitionForm.suggest_namespace("API", :api) == "api"
      assert ApiDefinitionForm.suggest_namespace("", :api) == ""
      assert ApiDefinitionForm.suggest_namespace(nil, :library) == ""
    end
  end

  test "an API definition with hosts has no Library badge", ctx do
    definition = definition!(ctx)
    {:ok, view, _html} = live(ctx.conn, @tab_path)

    assert has_element?(view, "#pipelines-api-#{definition.id}")
    refute has_element?(view, "#pipelines-api-library-#{definition.id}")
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
