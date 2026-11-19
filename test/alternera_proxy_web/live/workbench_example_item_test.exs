defmodule AlterneraProxyWeb.WorkbenchExampleItemTest do
  @moduledoc """
  API examples in the Workbench: an example's own tab (`Workbench.ExampleItem`)
  saves its text, creates a new one under a checked key and takes its
  key, shows what does not fit and deletes it; the definition's Examples
  sub-tab lists them with their fit and Try, the Drift sub-tab counts them
  per operation, the flow's API section counts and lists them, and Try opens a Replay tab (`Workbench.ReplayItem`) on the
  example's request, from the API view and through a pipeline.

  As in `workbench_schema_item_test.exs`, the hook's events are pushed with
  `render_hook/3`.
  """

  # async: false — the Replay tab reads the application-wide settings cache.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]

  alias AlterneraProxy.Pipelines.ApiDefinitions.Import
  alias AlterneraProxy.Pipelines.ApiExample
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.YamlSource
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxyWeb.Components.ReplayModal
  alias AlterneraProxyWeb.Workbench
  alias AlterneraProxyWeb.Workbench.ApiDefinitionItem
  alias AlterneraProxyWeb.Workbench.ExampleItem
  alias AlterneraProxyWeb.Workbench.ReplayItem
  alias AlterneraProxyWeb.WorkbenchLive

  @host "orders.example.test"

  @text """
  openapi: 3.1.0
  info:
    title: Orders
    version: "1.0"
  paths:
    /orders/{id}:
      get:
        parameters:
          - name: id
            in: path
            required: true
            schema:
              type: string
            examples:
              found:
                value: o-1
        responses:
          "200":
            description: An order
            content:
              application/json:
                schema:
                  type: object
                  required: [id]
                examples:
                  found:
                    summary: An order that exists
                    value:
                      id: o-1
  """

  setup %{conn: conn} do
    set_feature_flag(:workbench_enabled, true)
    raise_module_level(WorkbenchLive, :info)
    raise_module_level(ReplayModal, :warning)

    tenant = create_tenant()
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    user = create_user(%{current_tenant_id: tenant.id})

    {:ok, %{definition: definition}} =
      Import.run(
        tenant.id,
        user,
        @text,
        {:new, %{name: "Orders", namespace: "orders", hosts: [@host]}}
      )

    [found] = examples(tenant, definition)

    {:ok,
     conn: log_in_user(conn, user),
     tenant: tenant,
     user: user,
     definition: definition,
     found: found}
  end

  defp examples(tenant, definition) do
    {:ok, rows} =
      ApiExample.for_definition(definition.id, tenant: tenant.id, authorize?: false)

    rows
  end

  defp mount_workbench(conn, key) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
    render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
    render_hook(view, "open", %{"item" => key})
    view
  end

  # GET /orders/{id} on the definition's host: it implements the operation.
  defp get_order_pipeline!(ctx) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: ctx.tenant.id,
        name: "Get order",
        host_pattern: @host,
        priority: 100,
        enabled: true,
        conditions: [
          %{"type" => "method", "operator" => "equals", "value" => "GET"},
          %{"type" => "path", "operator" => "template", "pattern" => "/orders/{id}"}
        ],
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      authorize?: false,
      tenant: ctx.tenant.id
    )
    |> Ash.create!(tenant: ctx.tenant.id)
  end

  defp open(view, key), do: render_hook(view, "open", %{"item" => key})

  defp tab_keys(view),
    do: :sys.get_state(view.pid).socket.assigns.tabs |> Map.fetch!(:tabs) |> Enum.map(& &1.key)

  defp change(view, params),
    do: view |> form("#p0-api-example-form", %{"example" => params}) |> render_change()

  describe "the example's tab" do
    test "shows the operation, the key and the summary, and that all fits", ctx do
      view = mount_workbench(ctx.conn, ExampleItem.key(ctx.tenant.id, ctx.found.id))

      assert has_element?(view, "#workbench-tab-0-select", "GET /orders/{id} · found")
      assert has_element?(view, "#p0-api-example-operation", "GET /orders/{id}")
      assert has_element?(view, "#p0-api-example-key", "found")
      assert has_element?(view, "#p0-api-example-summary", "An order that exists")
      assert has_element?(view, "#p0-api-example-checks-ok")
      assert has_element?(view, "#p0-api-example-body[data-language=yaml]")
      assert has_element?(view, "#wb-example-try:not([disabled])")
    end

    test "saves its text; a value that does not fit is a warning, not a refusal", ctx do
      view = mount_workbench(ctx.conn, ExampleItem.key(ctx.tenant.id, ctx.found.id))

      text = """
      summary: No id in the answer
      request:
        path:
          id: o-2
      responses:
        - status: "200"
          mediaType: application/json
          value: {}
      """

      change(view, %{"source" => text})
      # Try sends the saved example, so not while the text is unsaved.
      assert has_element?(view, "#wb-example-try[disabled]")
      view |> element("#wb-example-save") |> render_click()

      saved = Ash.get!(ApiExample, ctx.found.id, tenant: ctx.tenant.id, authorize?: false)
      assert saved.body["summary"] == "No id in the answer"
      assert saved.revision == 2
      assert has_element?(view, "#p0-api-example-checks-misfits", "response 200")
    end

    test "a name the operation lacks refuses the save", ctx do
      view = mount_workbench(ctx.conn, ExampleItem.key(ctx.tenant.id, ctx.found.id))

      change(view, %{"source" => "responses:\n  - status: \"500\"\n"})
      view |> element("#wb-example-save") |> render_click()

      assert has_element?(view, "#p0-api-example-error")

      assert ctx.found.revision ==
               Ash.get!(ApiExample, ctx.found.id, tenant: ctx.tenant.id, authorize?: false).revision
    end

    test "a new example starts from its operation, checks its key and takes its key", ctx do
      key = ExampleItem.key(ctx.tenant.id, {:new, ctx.definition.id, "GET /orders/{id}"})
      view = mount_workbench(ctx.conn, key)

      assert has_element?(view, "#workbench-tab-0-select", "New example of GET /orders/{id}")

      text =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#p0-api-example-body")
        |> LazyHTML.text()

      assert text =~ "status: '200'"
      assert text =~ "id: ''"

      change(view, %{"key" => "not a key"})
      view |> element("#wb-example-save") |> render_click()
      assert render(view) =~ "letters, digits"

      change(view, %{"key" => "second-order"})
      view |> element("#wb-example-save") |> render_click()

      assert [_found, %ApiExample{key: "second-order"} = created] =
               ctx.tenant |> examples(ctx.definition) |> Enum.sort_by(&(&1.key != "found"))

      assert tab_keys(view) == [ExampleItem.key(ctx.tenant.id, created.id)]
    end

    test "a schema saved in the definition shows in its checks at once", ctx do
      view = mount_workbench(ctx.conn, ExampleItem.key(ctx.tenant.id, ctx.found.id))
      assert has_element?(view, "#p0-api-example-checks-ok")

      required = ["paths", "/orders/{id}", "get", "responses", "200", "content"]

      source =
        ctx.definition.document
        |> put_in(required ++ ["application/json", "schema", "required"], ["id", "total"])
        |> YamlSource.write()

      ctx.definition
      |> Ash.Changeset.for_update(:update, %{source: source},
        authorize?: false,
        tenant: ctx.tenant.id
      )
      |> Ash.update!()

      send(view.pid, {:api_definitions_changed, ctx.tenant.id})
      assert has_element?(view, "#p0-api-example-checks-misfits", "response 200")
    end

    test "an empty path value is something to fill in, not a request Try fills in", ctx do
      key = ExampleItem.key(ctx.tenant.id, {:new, ctx.definition.id, "GET /orders/{id}"})
      view = mount_workbench(ctx.conn, key)

      change(view, %{"key" => "blank-id"})
      view |> element("#wb-example-save") |> render_click()

      refute has_element?(view, "#p0-api-example-checks-ok")
      assert render(view) =~ "path parameter id is empty"
    end

    test "Delete removes it and closes the tab", ctx do
      view = mount_workbench(ctx.conn, ExampleItem.key(ctx.tenant.id, ctx.found.id))
      view |> element("#wb-example-delete") |> render_click()

      assert examples(ctx.tenant, ctx.definition) == []
      assert tab_keys(view) == []
    end
  end

  describe "the definition's tab" do
    test "the Examples sub-tab lists them with fit and Try, and opens New example", ctx do
      view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))

      view
      |> element("#p0-api-definition-tabs button[phx-value-tab=examples]")
      |> render_click()

      row = "#p0-api-definition-examples-table-#{ctx.found.id}"
      assert has_element?(view, row, "An order that exists")
      assert has_element?(view, "#p0-api-definition-examples-table-fit-#{ctx.found.id}", "Fits")

      assert has_element?(
               view,
               ~s(#p0-api-definition-examples-table-try-#{ctx.found.id}[data-workbench-open="replay:example:#{ctx.found.id}"])
             )

      view
      |> form("#p0-api-definition-examples-new-form", %{"operation" => "GET /orders/{id}"})
      |> render_change()

      view
      |> form("#p0-api-definition-examples-new-form", %{"operation" => "GET /orders/{id}"})
      |> render_submit()

      assert ExampleItem.key(ctx.tenant.id, {:new, ctx.definition.id, "GET /orders/{id}"}) in tab_keys(
               view
             )
    end

    test "the Drift sub-tab counts an operation's examples on its line", ctx do
      view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))

      assert has_element?(view, "[id$='-examples']", "1 example")
    end
  end

  describe "the flow's API section" do
    test "counts an operation's examples, lists them with Try, and follows a new one", ctx do
      pipeline = get_order_pipeline!(ctx)
      flow_key = "pipeline-flow:#{pipeline.id}"
      flow = Workbench.item_dom_id(flow_key) <> "-flow"
      line = "#{ctx.definition.id}-get-orders-id"
      view = mount_workbench(ctx.conn, flow_key)

      assert has_element?(view, "##{flow}-api-examples-#{line}", "1 example")
      view |> element("##{flow}-api-examples-#{line}") |> render_click()

      assert has_element?(
               view,
               ~s(##{flow}-api-example-open-#{ctx.found.id}[data-workbench-open="#{ExampleItem.key(ctx.tenant.id, ctx.found.id)}"])
             )

      try_key =
        ReplayItem.key_for(%{
          example: %{example_id: ctx.found.id},
          pipeline: %{id: to_string(pipeline.id)}
        })

      assert has_element?(
               view,
               ~s(##{flow}-api-example-try-#{ctx.found.id}[data-workbench-open="#{try_key}"])
             )

      {:ok, _example} =
        ApiExample.create(
          %{
            tenant_id: ctx.tenant.id,
            api_definition_id: ctx.definition.id,
            operation: "GET /orders/{id}",
            key: "missing",
            source: "summary: An order that does not exist\n"
          },
          actor: ctx.user,
          tenant: ctx.tenant.id
        )

      send(view.pid, {:api_definitions_changed, ctx.tenant.id})
      # The section reads again on a `send_update`, queued behind this render.
      _html = render(view)
      assert has_element?(view, "##{flow}-api-examples-#{line}", "2 examples")
      assert has_element?(view, "##{flow}-api-example-list-#{line}", "missing")
    end
  end

  describe "Try" do
    test "keys name an example, with or without a pipeline" do
      example = Ecto.UUID.generate()
      pipeline = Ecto.UUID.generate()

      assert ReplayItem.key_for(%{example: %{example_id: example}}) == "replay:example:#{example}"

      assert ReplayItem.key_for(%{example: %{example_id: example}, pipeline: %{id: pipeline}}) ==
               "replay:example:#{example}?pipeline=#{pipeline}"

      assert {:ok, {ReplayItem, _id}} = Workbench.parse_key("replay:example:#{example}")
      assert Workbench.parse_key("replay:example:nope") == :error
    end

    test "from the API view: the definition's host, the path filled in, the example named",
         ctx do
      key = ReplayItem.key_for(%{example: %{example_id: ctx.found.id}})
      view = mount_workbench(ctx.conn, key)

      assert has_element?(view, "#workbench-tab-0-select", "Try · GET /orders/{id} found")
      assert render(view) =~ "https://#{@host}/orders/o-1"

      assert has_element?(
               view,
               "##{Workbench.item_dom_id(key)}-replay-example",
               "An order that exists"
             )
    end

    test "through a pipeline: under the pipeline's name", ctx do
      pipeline = get_order_pipeline!(ctx)

      key =
        ReplayItem.key_for(%{
          example: %{example_id: ctx.found.id},
          pipeline: %{id: to_string(pipeline.id)}
        })

      view = mount_workbench(ctx.conn, key)
      open(view, key)

      assert has_element?(view, "#p0-replay-pipeline-pill", "Get order")
      assert render(view) =~ "https://#{@host}/orders/o-1"
    end
  end
end
