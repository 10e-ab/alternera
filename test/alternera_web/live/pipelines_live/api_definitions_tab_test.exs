defmodule AlterneraWeb.PipelinesLive.ApiDefinitionsTabTest do
  @moduledoc """
  The APIs tab of the Pipelines page (`/pipelines?pipelines_tab=apis`,
  `PipelinesLive.ApiDefinitionsTab`): the list with each definition's
  hosts, its counts (operations, examples, schemas), its drift and its
  version, the last two arriving after the list; an opened row as the
  definition to read (its operations, each unfolding its examples'
  requests and expectations and its drift), for a reader too; New, Import
  (an uploaded OpenAPI file) and Generate (from the pipelines) in the
  dialog; a refused save shown under its field; Delete; a reader's list
  without the writing buttons; a write elsewhere reaching the list; and
  each definition's Draft, Active and Live versions, arriving after the
  list too.
  """
  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.ReverseProxyTestHelpers, only: [create_reverse_site!: 2]

  alias Alternera.Accounts.MemberName
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.ApiDefinitions.Versions
  alias Alternera.Pipelines.ApiExample
  alias Alternera.Pipelines.ApiExamples
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Schema
  alias AlterneraWeb.PipelinesLive.ApiDefinitionForm
  alias AlterneraWeb.PipelinesLive.ApiDefinitionsTab
  alias AlterneraWeb.Workbench.ApiDefinitionItem
  alias AlterneraWeb.Workbench.ExampleItem
  alias AlterneraWeb.WorkbenchLive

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
    # From traffic opens its result in the Workbench.
    assert has_element?(view, "#pipelines-apis-traffic")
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

  test "the name cell says the counts in words, singular and plural", ctx do
    shop = definition!(ctx)

    one =
      definition!(ctx, %{
        name: "One",
        namespace: "one",
        hosts: ["one.example.com"],
        document: %{
          "openapi" => "3.1.0",
          "info" => %{"title" => "One", "version" => "1"},
          "paths" => %{"/ping" => %{"get" => %{"responses" => %{}}}}
        }
      })

    example!(ctx, one, "GET /ping", "up")
    schema!(ctx, "one/Ping")

    {:ok, view, _html} = live(ctx.conn, @tab_path)

    assert has_element?(view, "#pipelines-api-operations-#{shop.id}", "2 operations")
    assert has_element?(view, "#pipelines-api-examples-#{shop.id}", "0 examples")
    assert has_element?(view, "#pipelines-api-schemas-#{shop.id}", "0 schemas")
    assert has_element?(view, "#pipelines-api-operations-#{one.id}", "1 operation")
    refute has_element?(view, "#pipelines-api-operations-#{one.id}", "operations")
    assert has_element?(view, "#pipelines-api-examples-#{one.id}", "1 example")
    refute has_element?(view, "#pipelines-api-examples-#{one.id}", "examples")
    assert has_element?(view, "#pipelines-api-schemas-#{one.id}", "1 schema")
    refute has_element?(view, "#pipelines-api-schemas-#{one.id}", "schemas")
  end

  test "the Drift and Version cells arrive after the list", ctx do
    definition = definition!(ctx)
    {:ok, view, _html} = live(ctx.conn, @tab_path)

    # No pipeline answers either operation: both drift.
    assert render_async(view) =~ "Drift in 2 of 2"
    assert has_element?(view, "#pipelines-api-drift-#{definition.id}", "Drift in 2 of 2")
    assert has_element?(view, "#pipelines-api-revision-#{definition.id}", "rev 1")
    refute has_element?(view, "#pipelines-api-revision-#{definition.id}-release")
  end

  defp get_orders_pipeline!(ctx) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: ctx.tenant.id,
        name: "List orders",
        host_pattern: @host,
        priority: 100,
        conditions: [
          %{"type" => "method", "operator" => "equals", "value" => "GET"},
          %{"type" => "path", "operator" => "template", "pattern" => "/orders"}
        ],
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      tenant: ctx.tenant.id,
      actor: ctx.user
    )
    |> Ash.create!(tenant: ctx.tenant.id)
  end

  # The tab's own state (`:sys`, the LiveView's components): what no
  # message from outside can bring about, a drift read that failed.
  defp update_tab_assigns(view, fun) do
    :sys.replace_state(view.pid, fn %{components: {by_cid, ids, uuids}} = state ->
      by_cid =
        Map.new(by_cid, fn
          {cid, {ApiDefinitionsTab, id, assigns, private, prints}} ->
            {cid, {ApiDefinitionsTab, id, fun.(assigns), private, prints}}

          other ->
            other
        end)

      %{state | components: {by_cid, ids, uuids}}
    end)
  end

  defp tab_assigns(view) do
    %{components: {by_cid, _ids, _uuids}} = :sys.get_state(view.pid)

    Enum.find_value(by_cid, fn
      {_cid, {ApiDefinitionsTab, _id, assigns, _private, _prints}} -> assigns
      _other -> nil
    end)
  end

  test "the Drift cell follows a pipeline written in the tenant", ctx do
    definition = definition!(ctx)
    {:ok, view, _html} = live(ctx.conn, @tab_path)
    open_row(view, definition)
    assert has_element?(view, "#pipelines-api-drift-#{definition.id}", "Drift in 2 of 2")
    assert has_element?(view, "#pipelines-api-op-#{definition.id}-0-drift", "Not implemented")

    # The page hears the pipeline's own broadcast and tells the tab, which
    # reads the drift again half a second later: the list's cell and the
    # opened row's operation both follow, the definitions as they were.
    get_orders_pipeline!(ctx)
    _state = :sys.get_state(view.pid)
    assert tab_assigns(view).drift_refresh == :scheduled

    Process.sleep(600)
    _state = :sys.get_state(view.pid)
    render_async(view)

    assert has_element?(view, "#pipelines-api-drift-#{definition.id}", "Drift in 1 of 2")
    refute has_element?(view, "#pipelines-api-op-#{definition.id}-0-drift", "Not implemented")
    assert has_element?(view, "#pipelines-api-op-#{definition.id}-1-drift", "Not implemented")
    assert tab_assigns(view).drift_refresh == nil
  end

  test "a list read again after an example was saved makes no drift report", ctx do
    definition = definition!(ctx)
    {:ok, view, _html} = live(ctx.conn, @tab_path)
    render_async(view)
    assert has_element?(view, "#pipelines-api-drift-#{definition.id}", "Drift in 2 of 2")

    # A value no report would give: it stays while nothing a report reads
    # has changed, so it shows whether one was made.
    marked = {:ok, %{total: 9, drifting: 7, rows: %{}}}

    update_tab_assigns(view, fn assigns ->
      put_in(assigns.drifts.values[definition.id], marked)
    end)

    example!(ctx, definition, "GET /orders", "one")
    send(view.pid, {:api_definitions_changed, ctx.tenant.id})
    _state = :sys.get_state(view.pid)
    render_async(view)

    assert has_element?(view, "#pipelines-api-examples-#{definition.id}", "1 example")
    assert has_element?(view, "#pipelines-api-drift-#{definition.id}", "Drift in 7 of 9")

    # A save of the definition itself is read for.
    {:ok, _saved} =
      ApiDefinition.update(definition, %{description: "Changed"},
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    _state = :sys.get_state(view.pid)
    render_async(view)
    assert has_element?(view, "#pipelines-api-drift-#{definition.id}", "Drift in 2 of 2")
  end

  test "an unfolded operation links to the pipelines that answer it", ctx do
    definition = definition!(ctx)
    pipeline = get_orders_pipeline!(ctx)
    {:ok, view, _html} = live(ctx.conn, @tab_path)
    open_row(view, definition)

    get = "#pipelines-api-op-#{definition.id}-0"
    post = "#pipelines-api-op-#{definition.id}-1"
    view |> element(get <> "-toggle") |> render_click()
    view |> element(post <> "-toggle") |> render_click()

    link = get <> "-pipeline-0"
    assert has_element?(view, link, "List orders")
    assert has_element?(view, ~s(#{link}[href^="/pipelines/#{pipeline.id}/flow"]))
    assert has_element?(view, ~s(#{link}[data-workbench-open="pipeline-flow:#{pipeline.id}"]))
    # No pipeline answers the POST: no line of pipelines.
    refute has_element?(view, post <> "-pipelines")
  end

  test "an opened row links to its docs, and an operation to its place in them", ctx do
    definition = definition!(ctx)
    {:ok, view, _html} = live(ctx.conn, @tab_path)
    open_row(view, definition)

    docs = "#pipelines-api-docs-#{definition.id}"
    assert has_element?(view, ~s(#{docs}[href^="/pipelines/apis/#{definition.id}/docs"]))

    assert has_element?(
             view,
             ~s(#{docs}[data-workbench-open="api-docs:#{ctx.tenant.id}:#{definition.id}"])
           )

    get = "#pipelines-api-op-#{definition.id}-0"
    view |> element(get <> "-toggle") |> render_click()

    assert has_element?(
             view,
             ~s(#{get}-docs[data-workbench-open="api-docs:#{ctx.tenant.id}:#{definition.id}?operation=GET+%2Forders"])
           )

    assert has_element?(view, ~s(#{get}-docs[href*="operation=GET+%2Forders"]))
  end

  test "opening a row whose drift could not be read reads it again", ctx do
    definition = definition!(ctx)
    {:ok, view, _html} = live(ctx.conn, @tab_path)
    render_async(view)

    update_tab_assigns(view, fn assigns ->
      put_in(assigns.drifts.values[definition.id], :error)
    end)

    open_row(view, definition)

    assert {:ok, %{total: 2, drifting: 2}} = tab_assigns(view).drifts.values[definition.id]
    assert has_element?(view, "#pipelines-api-drift-#{definition.id}", "Drift in 2 of 2")
  end

  test "the examples of a row closed before they arrive are dropped", ctx do
    definition = definition!(ctx)
    {:ok, view, _html} = live(ctx.conn, @tab_path)
    render_async(view)

    row = element(view, ~s(#row-#{definition.id} .main-row-content))
    render_click(row)
    render_click(row)
    render_async(view)
    _state = :sys.get_state(view.pid)

    assert tab_assigns(view).details == %{}
    refute has_element?(view, "#pipelines-api-details-#{definition.id}")
  end

  test "api_definition in the address opens that definition's row, once", ctx do
    definition = definition!(ctx)
    other = definition!(ctx, %{name: "Other", namespace: "other", hosts: ["other.example.com"]})

    {:ok, view, _html} = live(ctx.conn, @tab_path <> "&api_definition=#{definition.id}")
    render_async(view)

    assert has_element?(view, "#pipelines-api-details-#{definition.id}")
    refute has_element?(view, "#pipelines-api-details-#{other.id}")
    # The address loses it, so a reload does not open the row again.
    assert_patch(view, @tab_path)
  end

  test "an api_definition the tenant has not opens nothing", ctx do
    definition = definition!(ctx)

    {:ok, view, _html} = live(ctx.conn, @tab_path <> "&api_definition=#{Ecto.UUID.generate()}")
    render_async(view)

    refute has_element?(view, "#pipelines-api-details-#{definition.id}")
    assert MapSet.size(tab_assigns(view).expanded_ids) == 0
  end

  test "what is kept of a definition goes when the definition does", ctx do
    definition = definition!(ctx)
    kept = definition!(ctx, %{name: "Other", namespace: "other", hosts: ["other.example.com"]})
    {:ok, view, _html} = live(ctx.conn, @tab_path)
    open_row(view, definition)
    view |> element("#pipelines-api-op-#{definition.id}-0-toggle") |> render_click()

    :ok = ApiDefinition.destroy(definition, actor: ctx.user, tenant: ctx.tenant.id)
    _state = :sys.get_state(view.pid)
    render_async(view)

    assigns = tab_assigns(view)
    assert Map.keys(assigns.drifts.values) == [kept.id]
    assert Map.keys(assigns.drifts.bases) == [kept.id]
    assert Map.keys(assigns.releases) == [kept.id]
    assert assigns.details == %{}
    assert assigns.open_operations == %{}
    assert MapSet.size(assigns.expanded_ids) == 0
  end

  test "a select_example without its operation or example is ignored", ctx do
    definition = definition!(ctx)
    {:ok, view, _html} = live(ctx.conn, @tab_path)

    for params <- [
          %{"definition_id" => definition.id},
          %{"definition_id" => definition.id, "operation" => "GET /orders"},
          %{"id" => definition.id}
        ] do
      view |> with_target("#pipelines-apis-tab") |> render_hook("select_example", params)
    end

    assert Process.alive?(view.pid)
    assert tab_assigns(view).selected_examples == %{}
    assert has_element?(view, "#pipelines-api-#{definition.id}")
  end

  test "the Version cell says the highest release; the opened row who made it", ctx do
    definition = definition!(ctx)

    for version <- ["1.0.0", "1.10.0", "1.2.0"] do
      {:ok, _release} =
        Versions.release(ctx.tenant.id, definition.id, version, actor: ctx.user)
    end

    {:ok, view, _html} = live(ctx.conn, @tab_path)
    render_async(view)

    assert has_element?(view, "#pipelines-api-revision-#{definition.id}-release", "1.10.0")
    assert has_element?(view, "#pipelines-api-revision-#{definition.id}", "rev 1")

    open_row(view, definition)

    assert has_element?(view, "#pipelines-api-details-released-#{definition.id}", "1.10.0")

    assert has_element?(
             view,
             "#pipelines-api-details-released-#{definition.id}",
             MemberName.shown(ctx.user)
           )
  end

  test "a schema library has no drift to say and only its schemas counted", ctx do
    library =
      definition!(ctx, %{
        name: "Common",
        namespace: "common",
        hosts: [],
        document: %{
          "openapi" => "3.1.0",
          "info" => %{"title" => "Common", "version" => "1"},
          "paths" => %{}
        }
      })

    schema = schema!(ctx, "common/Money")
    {:ok, view, _html} = live(ctx.conn, @tab_path)
    render_async(view)

    assert has_element?(view, "#pipelines-api-drift-#{library.id}", "-")
    assert has_element?(view, "#pipelines-api-schemas-#{library.id}", "1 schema")
    refute has_element?(view, "#pipelines-api-operations-#{library.id}")
    refute has_element?(view, "#pipelines-api-examples-#{library.id}")

    # Opened, it lists the schemas it owns, each a link to its Workbench tab,
    # and no operations.
    open_row(view, library)
    assert has_element?(view, "#pipelines-api-details-schemas-#{library.id}", "common/Money")
    assert has_element?(view, "#pipelines-api-schema-open-#{schema.id}")
    refute has_element?(view, "#pipelines-api-details-operations-#{library.id}")
  end

  test "the document's own components.schemas are counted and listed beside the registry's",
       ctx do
    definition =
      definition!(ctx, %{
        name: "Inline",
        namespace: "inline",
        hosts: [],
        document: %{
          "openapi" => "3.1.0",
          "info" => %{"title" => "Inline", "version" => "1"},
          "paths" => %{},
          "components" => %{"schemas" => %{"Item" => %{"type" => "object"}, "Cart" => %{}}}
        }
      })

    schema!(ctx, "inline/Money")
    {:ok, view, _html} = live(ctx.conn, @tab_path)
    render_async(view)

    assert has_element?(view, "#pipelines-api-schemas-#{definition.id}", "3 schemas")

    open_row(view, definition)
    details = "#pipelines-api-details-schemas-#{definition.id}"
    assert has_element?(view, details, "Schemas (3)")
    assert has_element?(view, details, "inline/Money")
    assert has_element?(view, "#pipelines-api-component-schema-#{definition.id}-Cart", "Cart")
    assert has_element?(view, "#pipelines-api-component-schema-#{definition.id}-Item", "Item")
  end

  describe "an opened row" do
    setup ctx do
      definition =
        definition!(ctx, %{
          document: %{
            "openapi" => "3.1.0",
            "info" => %{"title" => "Shop", "version" => "1"},
            "paths" => %{
              "/orders" => %{
                "get" => %{
                  "summary" => "List the orders",
                  "description" => "Every order of the caller, newest first.",
                  "parameters" => [
                    %{"name" => "status", "in" => "query", "schema" => %{"type" => "string"}},
                    %{
                      "name" => "Accept-Language",
                      "in" => "header",
                      "schema" => %{"type" => "string"}
                    }
                  ],
                  "responses" => %{
                    "200" => %{
                      "description" => "The orders",
                      "content" => %{
                        "application/json" => %{"schema" => %{"type" => "array"}}
                      }
                    },
                    "404" => %{"description" => "No such caller"}
                  }
                },
                "post" => %{"responses" => %{}}
              }
            }
          }
        })

      open =
        example!(ctx, definition, "GET /orders", "open", """
        summary: The open orders
        request:
          query:
            status: open
          headers:
            Accept-Language: en
        responses:
          - status: "200"
            mediaType: application/json
            value:
              - id: ord_1
        """)

      shipped =
        example!(ctx, definition, "GET /orders", "shipped", """
        summary: The shipped orders
        request:
          query:
            status: shipped
        responses:
          - status: "200"
            mediaType: application/json
            value:
              - id: ord_2
          - status: "404"
        """)

      {:ok, definition: definition, open: open, shipped: shipped}
    end

    test "lists the operations, each with its examples and its drift", ctx do
      %{definition: definition} = ctx
      {:ok, view, _html} = live(ctx.conn, @tab_path)
      open_row(view, definition)

      get = "#pipelines-api-op-#{definition.id}-0"
      post = "#pipelines-api-op-#{definition.id}-1"

      assert has_element?(view, "#pipelines-api-details-operations-#{definition.id}")
      assert has_element?(view, get <> "-toggle", "/orders")
      assert has_element?(view, get <> "-toggle", "GET")
      assert has_element?(view, post <> "-toggle", "POST")
      # A line carries no count of its examples.
      refute has_element?(view, get <> "-examples")
      # No pipeline answers them.
      assert has_element?(view, get <> "-drift", "Not implemented")
      assert has_element?(view, post <> "-drift", "Not implemented")
      # Folded until opened.
      refute has_element?(view, get <> "-details")
    end

    test "an unfolded operation shows an example's request beside what it expects", ctx do
      %{definition: definition, open: open, shipped: shipped} = ctx
      {:ok, view, _html} = live(ctx.conn, @tab_path)
      open_row(view, definition)

      get = "#pipelines-api-op-#{definition.id}-0"
      view |> element(get <> "-toggle") |> render_click()

      assert has_element?(view, get <> "-details", "Every order of the caller, newest first.")
      assert has_element?(view, get <> ~s(-toggle[aria-expanded="true"]))
      # The first example is the one shown.
      assert has_element?(view, ~s(#pipelines-api-example-#{open.id}[aria-checked="true"]))
      assert has_element?(view, ~s(#pipelines-api-example-#{shipped.id}[aria-checked="false"]))
      assert has_element?(view, get <> ~s(-example[data-example="#{open.id}"]))
      assert has_element?(view, get <> "-example-request-path", "/orders?status=open")
      assert has_element?(view, get <> "-example-request", "Accept-Language")
      assert has_element?(view, get <> "-example-response-0", "200")
      assert has_element?(view, get <> "-example-response-body-0-code", "ord_1")
      assert has_element?(view, get <> "-example-fit", "Valid")
      assert has_element?(view, get <> "-drift-facts", "No pipeline answers it.")
      assert has_element?(view, get <> "-example-open")
      assert has_element?(view, get <> "-example-try")

      # The line folds it again.
      view |> element(get <> "-toggle") |> render_click()
      refute has_element?(view, get <> "-details")
    end

    test "choosing another example shows that one", ctx do
      %{definition: definition, open: open, shipped: shipped} = ctx
      {:ok, view, _html} = live(ctx.conn, @tab_path)
      open_row(view, definition)

      get = "#pipelines-api-op-#{definition.id}-0"
      view |> element(get <> "-toggle") |> render_click()
      view |> element("#pipelines-api-example-#{shipped.id}") |> render_click()

      assert has_element?(view, ~s(#pipelines-api-example-#{shipped.id}[aria-checked="true"]))
      assert has_element?(view, ~s(#pipelines-api-example-#{open.id}[aria-checked="false"]))
      assert has_element?(view, get <> ~s(-example[data-example="#{shipped.id}"]))
      assert has_element?(view, get <> "-example-request-path", "/orders?status=shipped")
      assert has_element?(view, get <> "-example-response-body-0-code", "ord_2")
      assert has_element?(view, get <> "-example-response-1", "404")
    end

    test "an operation without examples says so", ctx do
      %{definition: definition} = ctx
      {:ok, view, _html} = live(ctx.conn, @tab_path)
      open_row(view, definition)

      post = "#pipelines-api-op-#{definition.id}-1"
      view |> element(post <> "-toggle") |> render_click()

      assert has_element?(view, post <> "-examples-none")
      refute has_element?(view, post <> "-example-picker")
    end

    test "the examples come in the order set by hand, the first one shown", ctx do
      %{definition: definition} = ctx
      placed = example!(ctx, definition, "POST /orders", "placed")
      # "generated" sorts before "placed" by key; a new example lands last.
      generated = example!(ctx, definition, "POST /orders", "generated")

      {:ok, view, _html} = live(ctx.conn, @tab_path)
      open_row(view, definition)
      post = "#pipelines-api-op-#{definition.id}-1"
      view |> element(post <> "-toggle") |> render_click()

      first = fn example ->
        ~s(#{post}-example-picker button:first-child#pipelines-api-example-#{example.id}[aria-checked="true"])
      end

      assert has_element?(view, first.(placed))
      assert has_element?(view, ~s(#pipelines-api-example-#{generated.id}[aria-checked="false"]))

      # Moved elsewhere (the editor's arrows): the open row hears the move's
      # own broadcast and reads the order again.
      assert {:ok, :moved} = ApiExamples.move(generated, :up, actor: ctx.user)
      _state = :sys.get_state(view.pid)
      render_async(view)

      assert has_element?(view, first.(generated))
      assert has_element?(view, ~s(#pipelines-api-example-#{placed.id}[aria-checked="false"]))
    end

    test "more than four examples are picked from a select", ctx do
      %{definition: definition} = ctx

      [first | _rest] =
        examples =
        for key <- ~w(a b c d e), do: example!(ctx, definition, "POST /orders", key)

      last = List.last(examples)

      {:ok, view, _html} = live(ctx.conn, @tab_path)
      open_row(view, definition)
      post = "#pipelines-api-op-#{definition.id}-1"
      view |> element(post <> "-toggle") |> render_click()

      refute has_element?(view, post <> "-example-picker")
      assert has_element?(view, ~s(#pipelines-api-example-#{first.id}[selected]))

      view
      |> form(post <> "-example-select-form", %{"example" => last.id})
      |> render_change()

      assert has_element?(view, ~s(#pipelines-api-example-#{last.id}[selected]))
      refute has_element?(view, ~s(#pipelines-api-example-#{first.id}[selected]))
      assert has_element?(view, post <> "-example", "e")
    end

    test "an example added elsewhere reaches the opened row", ctx do
      %{definition: definition} = ctx
      {:ok, view, _html} = live(ctx.conn, @tab_path)
      open_row(view, definition)

      post = "#pipelines-api-op-#{definition.id}-1"
      view |> element(post <> "-toggle") |> render_click()
      assert has_element?(view, post <> "-examples-none")

      added = example!(ctx, definition, "POST /orders", "new")
      send(view.pid, {:api_definitions_changed, ctx.tenant.id})
      _state = :sys.get_state(view.pid)
      render_async(view)

      # A lone example is named in plain text, with no picker around it.
      assert has_element?(view, "#pipelines-api-example-#{added.id}", "new")
      refute has_element?(view, post <> "-example-picker")
    end

    test "an example renamed elsewhere shows its new key in the opened row", ctx do
      %{definition: definition, open: open} = ctx
      {:ok, view, _html} = live(ctx.conn, @tab_path)
      open_row(view, definition)

      get = "#pipelines-api-op-#{definition.id}-0"
      view |> element(get <> "-toggle") |> render_click()
      assert has_element?(view, "#pipelines-api-example-#{open.id}", "open")

      # The save's own broadcast (`ApiExample.saved/3`), not one sent here.
      {:ok, _renamed} =
        ApiExample.update(open, %{key: "still-open"}, actor: ctx.user, tenant: ctx.tenant.id)

      _state = :sys.get_state(view.pid)
      render_async(view)

      assert has_element?(view, "#pipelines-api-example-#{open.id}", "still-open")
    end

    test "with the Workbench an example opens in its editor and in Try", ctx do
      %{definition: definition, open: open} = ctx

      {:ok, view, _html} = live(ctx.conn, @tab_path)
      open_row(view, definition)

      get = "#pipelines-api-op-#{definition.id}-0"
      view |> element(get <> "-toggle") |> render_click()

      assert has_element?(
               view,
               get <>
                 ~s(-example-open[data-workbench-open="#{ExampleItem.key(ctx.tenant.id, open.id)}"])
             )

      assert has_element?(
               view,
               get <> ~s(-example-try[data-workbench-open="replay:example:#{open.id}"])
             )
    end
  end

  # A row's line opens the definition to read; its examples and (when the
  # list's has not arrived) its drift are read in a task.
  defp open_row(view, definition) do
    view |> element(~s(#row-#{definition.id} .main-row-content)) |> render_click()
    render_async(view)
    assert has_element?(view, "#pipelines-api-details-#{definition.id}")
  end

  defp example!(ctx, definition, operation, key, source \\ nil) do
    {:ok, example} =
      ApiExample.create(
        %{
          tenant_id: ctx.tenant.id,
          api_definition_id: definition.id,
          operation: operation,
          key: key,
          source: source || "summary: #{key}\n"
        },
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    example
  end

  defp schema!(ctx, name) do
    {:ok, schema} =
      Schema.create(
        %{tenant_id: ctx.tenant.id, name: name, body: %{"type" => "object"}},
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    schema
  end

  test "a definition not released has no Active or Live version", ctx do
    definition = definition!(ctx)
    {:ok, view, _html} = live(ctx.conn, @tab_path)
    render_async(view)

    line = "#pipelines-api-versions-#{definition.id}"
    assert has_element?(view, "#{line}-draft", "—")
    assert has_element?(view, "#{line}-active", "none")
    assert has_element?(view, "#{line}-live", "—")
    refute has_element?(view, "#{line}-pending")
  end

  test "shows Draft, Active and Live; without release control Active is live at once", ctx do
    definition = definition!(ctx)

    {:ok, _release} =
      Versions.release(ctx.tenant.id, definition.id, "1.0.0", actor: ctx.user)

    {:ok, definition} =
      ApiDefinition.make_active(definition, "1.0.0", actor: ctx.user, tenant: ctx.tenant.id)

    {:ok, view, _html} = live(ctx.conn, @tab_path)
    render_async(view)

    line = "#pipelines-api-versions-#{definition.id}"
    assert has_element?(view, "#{line}-draft", "same as 1.0.0")
    assert has_element?(view, "#{line}-active", "1.0.0")
    assert has_element?(view, "#{line}-live", "1.0.0")
    refute has_element?(view, "#{line}-pending")

    document =
      put_in(definition.document, ["paths", "/stock"], %{"get" => %{"responses" => %{}}})

    {:ok, _saved} =
      ApiDefinition.update(definition, %{document: document},
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    # The save's broadcast reaches the page, which sends the reload on to
    # the tab as a message of its own, which starts the read.
    _state = :sys.get_state(view.pid)
    _ = render(view)
    render_async(view)
    assert has_element?(view, "#{line}-draft", "changed since 1.0.0")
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

  test "the Hosts box's placeholder puts each example host on a line of its own", ctx do
    {:ok, view, _html} = live(ctx.conn, @tab_path)
    open_dialog(view, "new")
    use_hosts(view)

    placeholder =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#api-definition-hosts")
      |> LazyHTML.attribute("placeholder")

    assert placeholder == ["shop.example.com\n*.api.example.com"]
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
    {:ok, view, _html} = live(ctx.conn, @tab_path)
    open_dialog(view, "traffic")
    assert has_element?(view, "#pipelines-apis-traffic-note", "last 7 days")
    use_hosts(view)

    view
    |> form("#pipelines-apis-dialog-form",
      api_definition: %{name: "Shop", namespace: "shop", hosts: @host}
    )
    |> render_submit()

    # The traffic is read in a task, and a document inferred from it: slow on
    # a loaded machine.
    render_async(view, 10_000)

    assert has_element?(view, "#pipelines-apis-dialog-form", "No request to these hosts")
    assert {:ok, nil} = by_name(ctx, "Shop")
  end

  test "From traffic creates the definition empty; the editor gets the inferred text", ctx do
    Alternera.ListFixtures.create_http_exchange(ctx.tenant, %{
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

    # The traffic is read in a task, and a document inferred from it: slow on
    # a loaded machine.
    render_async(view, 10_000)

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

    # Opened, a reader reads the whole definition, and nothing there writes.
    example!(ctx, definition, "GET /orders", "all")
    open_row(view, definition)
    get = "#pipelines-api-op-#{definition.id}-0"

    assert has_element?(view, "#pipelines-api-details-operations-#{definition.id}")
    assert has_element?(view, "#pipelines-api-details-facts-#{definition.id}", "shop")
    assert has_element?(view, get <> "-drift", "Not implemented")

    view |> element(get <> "-toggle") |> render_click()
    assert has_element?(view, get <> "-example-request-path", "/orders")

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

  test "the sidebar's quick filters: drifting, and unreleased changes", ctx do
    shop = definition!(ctx)

    calm =
      definition!(ctx, %{
        name: "Calm",
        namespace: "calm",
        hosts: ["calm.example.com"],
        document: %{
          "openapi" => "3.1.0",
          "info" => %{"title" => "Calm", "version" => "1"},
          "paths" => %{}
        }
      })

    {:ok, _release} = Versions.release(ctx.tenant.id, calm.id, "1.0.0", actor: ctx.user)

    {:ok, calm} =
      ApiDefinition.make_active(calm, "1.0.0", actor: ctx.user, tenant: ctx.tenant.id)

    {:ok, _saved} =
      ApiDefinition.update(calm, %{document: put_in(calm.document, ["info", "title"], "Calmer")},
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    {:ok, view, _html} = live(ctx.conn, @tab_path)
    render_async(view)
    _ = render(view)

    for {kind, count} <- [all: 2, drifting: 1, changed: 1],
        do: assert(has_element?(view, "#apis-quick-#{kind} .tabular-nums", "#{count}"))

    view |> element("#apis-quick-drifting") |> render_click()
    assert assert_patch(view) =~ "apis_show=drifting"
    assert has_element?(view, "#apis-quick-drifting[aria-pressed=true]")
    assert has_element?(view, "#pipelines-api-#{shop.id}")
    refute has_element?(view, "#pipelines-api-#{calm.id}")

    view |> element("#apis-quick-changed") |> render_click()
    assert assert_patch(view) =~ "apis_show=changed"
    assert has_element?(view, "#pipelines-api-#{calm.id}")
    refute has_element?(view, "#pipelines-api-#{shop.id}")
  end

  test "a quick filter that leaves no API says so", ctx do
    definition = definition!(ctx)
    {:ok, view, _html} = live(ctx.conn, @tab_path <> "&apis_show=changed")
    render_async(view)
    _ = render(view)
    assert has_element?(view, "#pipelines-apis-none-left", "No API changed since its release.")

    view |> element("#pipelines-apis-none-left button") |> render_click()
    assert has_element?(view, "#pipelines-api-#{definition.id}")
  end
end
