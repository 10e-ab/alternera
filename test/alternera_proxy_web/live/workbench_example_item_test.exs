defmodule AlterneraProxyWeb.WorkbenchExampleItemTest do
  @moduledoc """
  API examples in the Workbench: an example's own tab (`Workbench.ExampleItem`)
  saves its text, creates a new one under a checked key and takes its
  key, renames a saved one, shows what does not fit and deletes it; the definition's Examples
  sub-tab lists them with their fit and Try, the Drift sub-tab counts them
  per operation, the flow's API section and the editor's count and list them, and Try opens a Replay tab (`Workbench.ReplayItem`) on the
  example's request, from the API view and through a pipeline.

  As in `workbench_schema_item_test.exs`, the hook's events are pushed with
  `render_hook/3`.
  """

  # async: false — the Replay tab reads the application-wide settings cache.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]

  alias AlterneraProxy.Pipelines.ApiDefinitions.Import
  alias AlterneraProxy.Pipelines.ApiExample
  alias AlterneraProxy.Pipelines.ApiExamples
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

  # Two operations with no examples, appended to `@text`'s paths.
  @without_examples """
    /customers:
      get:
        responses:
          "200":
            description: The customers
            content:
              application/json:
                schema:
                  type: array
                  items:
                    type: object
                    required: [name]
                    properties:
                      name:
                        type: string
      post:
        requestBody:
          content:
            application/json:
              schema:
                type: object
                required: [name]
                properties:
                  name:
                    type: string
        responses:
          "201":
            description: Created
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
      assert has_element?(view, ~s(#p0-api-example-key-input[value="found"]))
      assert has_element?(view, "#p0-api-example-revision", "Revision 1")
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

    test "a new example starts from its operation's schemas, checks its key and takes it", ctx do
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
      assert text =~ "id: string"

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

      changed(view, ctx)
      assert has_element?(view, "#p0-api-example-checks-misfits", "response 200")
    end

    test "an empty path value is something to fill in, not a request Try fills in", ctx do
      key = ExampleItem.key(ctx.tenant.id, {:new, ctx.definition.id, "GET /orders/{id}"})
      view = mount_workbench(ctx.conn, key)

      change(view, %{
        "key" => "blank-id",
        "source" => "request:\n  path:\n    id: ''\nresponses:\n  - status: '200'\n"
      })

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

  describe "renaming" do
    defp stored(ctx, example \\ nil),
      do:
        Ash.get!(ApiExample, (example || ctx.found).id, tenant: ctx.tenant.id, authorize?: false)

    defp save(view), do: view |> element("#wb-example-save") |> render_click()

    test "a changed key is unsaved work; Save renames, and the tab is named after it", ctx do
      view = mount_workbench(ctx.conn, ExampleItem.key(ctx.tenant.id, ctx.found.id))
      assert has_element?(view, "#wb-example-save[disabled]")

      change(view, %{"key" => "found-order"})
      assert has_element?(view, "#wb-example-save:not([disabled])")
      assert has_element?(view, "#wb-example-discard:not([disabled])")
      # Try sends the saved example, so not while the key is unsaved either.
      assert has_element?(view, "#wb-example-try[disabled]")

      save(view)

      assert %{key: "found-order", revision: 2, source: source} = stored(ctx)
      assert source == ctx.found.source
      assert has_element?(view, "#workbench-tab-0-select", "GET /orders/{id} · found-order")
      assert has_element?(view, ~s(#p0-api-example-key-input[value="found-order"]))
      assert has_element?(view, "#p0-api-example-revision", "Revision 2")
      assert has_element?(view, "#wb-example-save[disabled]")
      assert has_element?(view, "#wb-example-try:not([disabled])")
      # The tab is the same one: its key is the example's id.
      assert tab_keys(view) == [ExampleItem.key(ctx.tenant.id, ctx.found.id)]
    end

    test "Close asks first while the key is unsaved", ctx do
      key = ExampleItem.key(ctx.tenant.id, ctx.found.id)
      view = mount_workbench(ctx.conn, key)

      change(view, %{"key" => "found-order"})
      render_hook(view, "close", %{"key" => key})

      assert has_element?(view, "#wb-example-close-warning")
      assert tab_keys(view) == [key]
    end

    test "a key outside the rule shows the rule and writes nothing", ctx do
      view = mount_workbench(ctx.conn, ExampleItem.key(ctx.tenant.id, ctx.found.id))

      change(view, %{"key" => "not a key", "source" => "summary: Changed\n"})
      save(view)

      assert has_element?(view, "#p0-api-example-head", "letters, digits")
      refute has_element?(view, "#p0-api-example-error")
      assert %{key: "found", revision: 1} = stored(ctx)
    end

    test "a key another example of the operation has is refused under the field", ctx do
      example!(ctx, "missing")
      view = mount_workbench(ctx.conn, ExampleItem.key(ctx.tenant.id, ctx.found.id))

      change(view, %{"key" => "missing"})
      save(view)

      assert has_element?(
               view,
               "#p0-api-example-head",
               "already used by another example of this operation"
             )

      refute has_element?(view, "#p0-api-example-error")
      assert %{key: "found", revision: 1} = stored(ctx)
      # Still unsaved, with what was typed.
      assert has_element?(view, ~s(#p0-api-example-key-input[value="missing"]))
      assert has_element?(view, "#wb-example-save:not([disabled])")
    end

    test "Discard puts the saved key back", ctx do
      view = mount_workbench(ctx.conn, ExampleItem.key(ctx.tenant.id, ctx.found.id))

      change(view, %{"key" => "found-order"})
      view |> element("#wb-example-discard") |> render_click()

      assert has_element?(view, ~s(#p0-api-example-key-input[value="found"]))
      assert has_element?(view, "#wb-example-save[disabled]")
      assert %{key: "found"} = stored(ctx)
    end

    test "a reader sees the key as text", ctx do
      reader = create_user()
      create_membership(reader, ctx.tenant, "log_viewer")

      view =
        mount_workbench(
          log_in_user(build_conn(), reader),
          ExampleItem.key(ctx.tenant.id, ctx.found.id)
        )

      assert has_element?(view, "#p0-api-example-key", "found")
      refute has_element?(view, "#p0-api-example-key-input")
      refute has_element?(view, "#wb-example-save")
    end

    test "a key outside the rule that was left alone still saves its text", ctx do
      # As an imported document's named example may be keyed.
      odd = example!(ctx, "odd key!")
      view = mount_workbench(ctx.conn, ExampleItem.key(ctx.tenant.id, odd.id))
      assert has_element?(view, ~s(#p0-api-example-key-input[value="odd key!"]))

      change(view, %{"source" => "summary: Changed\n"})
      save(view)

      refute has_element?(view, "#p0-api-example-head", "letters, digits")
      assert %{key: "odd key!", revision: 2, body: %{"summary" => "Changed"}} = stored(ctx, odd)
    end

    test "the definition's Examples list shows the new key without a reload", ctx do
      view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))

      view
      |> element("#p0-api-definition-tabs button[phx-value-tab=examples]")
      |> render_click()

      row = "#p0-api-definition-examples-table-#{ctx.found.id}"
      assert has_element?(view, row, "found")

      # The save's own broadcast (`ApiExample.saved/3`), not one sent here.
      {:ok, _renamed} =
        ApiExample.update(ctx.found, %{key: "renamed-order"},
          actor: ctx.user,
          tenant: ctx.tenant.id
        )

      _state = :sys.get_state(view.pid)
      assert has_element?(view, row, "renamed-order")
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
      assert has_element?(view, "#p0-api-definition-examples-table-fit-#{ctx.found.id}", "Valid")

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

    test "Generate examples plans, then makes one for each operation without", ctx do
      {:ok, %{definition: definition}} =
        Import.run(
          ctx.tenant.id,
          ctx.user,
          @text <> @without_examples,
          {:new, %{name: "Shop", namespace: "shop", hosts: ["shop.example.test"]}}
        )

      view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, definition.id))

      view
      |> element("#p0-api-definition-tabs button[phx-value-tab=examples]")
      |> render_click()

      view |> element("#p0-api-definition-examples-generate") |> render_click()

      plan = "#p0-api-definition-examples-generate-plan"
      assert has_element?(view, plan, "for 2 operations:")
      assert has_element?(view, plan <> "-operations", "GET /customers")
      assert has_element?(view, plan <> "-operations", "POST /customers")
      refute has_element?(view, plan <> "-operations", "GET /orders/{id}")

      assert has_element?(
               view,
               plan <> "-left",
               "1 operation already has examples and is left alone."
             )

      view |> element("#p0-api-definition-examples-generate-confirm") |> render_click()

      refute has_element?(view, plan)

      generated =
        ctx.tenant
        |> examples(definition)
        |> Enum.filter(&(&1.key == "generated"))
        |> Enum.map(& &1.operation)
        |> Enum.sort()

      assert generated == ["GET /customers", "POST /customers"]

      assert [%{key: "found"}] =
               ctx.tenant
               |> examples(definition)
               |> Enum.filter(&(&1.operation == "GET /orders/{id}"))

      for example <- examples(ctx.tenant, definition) do
        assert has_element?(view, "#p0-api-definition-examples-table-#{example.id}")
      end

      view |> element("#p0-api-definition-examples-generate") |> render_click()
      assert has_element?(view, plan <> "-none", "nothing to generate")

      view |> element("#p0-api-definition-examples-generate-cancel") |> render_click()
      refute has_element?(view, plan)
    end

    test "From traffic plans from the recorded traffic, then makes the examples", ctx do
      {:ok, %{definition: definition}} =
        Import.run(
          ctx.tenant.id,
          ctx.user,
          @text <> @without_examples,
          {:new, %{name: "Shop", namespace: "shop", hosts: ["shop.example.test"]}}
        )

      exchange =
        create_http_exchange(ctx.tenant, %{
          url: "https://shop.example.test/customers",
          response_headers: %{"content-type" => "application/json"},
          response_text_body: ~s([{"name":"Ada"}]),
          response_storage_type: :inline_text,
          response_body_size: 16
        })

      # Under no operation.
      create_http_exchange(ctx.tenant, %{url: "https://shop.example.test/nowhere"})

      view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, definition.id))

      view
      |> element("#p0-api-definition-tabs button[phx-value-tab=examples]")
      |> render_click()

      view |> element("#p0-api-definition-examples-traffic") |> render_click()
      render_async(view)

      plan = "#p0-api-definition-examples-traffic-plan"
      assert has_element?(view, plan <> "-read", "2 requests recorded")
      assert has_element?(view, plan <> "-read", "1 under no operation")
      assert has_element?(view, plan <> "-" <> exchange.id, "GET /customers")
      assert has_element?(view, plan <> "-" <> exchange.id, "traffic-200")
      assert has_element?(view, plan <> "-" <> exchange.id, "fits its schemas")

      view |> element("#p0-api-definition-examples-traffic-confirm") |> render_click()
      render_async(view)

      refute has_element?(view, plan)

      assert [%{key: "traffic-200", body: %{"responses" => [%{"value" => [%{"name" => "Ada"}]}]}}] =
               ctx.tenant
               |> examples(definition)
               |> Enum.filter(&(&1.operation == "GET /customers"))

      # Again: the key is taken, so nothing is left to make.
      view |> element("#p0-api-definition-examples-traffic") |> render_click()
      render_async(view)
      assert has_element?(view, plan <> "-none")
      assert has_element?(view, plan, "1 operation status has its example already")

      view |> element("#p0-api-definition-examples-traffic-cancel") |> render_click()
      refute has_element?(view, plan)
    end

    defp examples_view(conn, ctx) do
      view = mount_workbench(conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))

      view
      |> element("#p0-api-definition-tabs button[phx-value-tab=examples]")
      |> render_click()

      view
    end

    # The examples' keys as the table lists them.
    defp listed_keys(view) do
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(
        ~s(#p0-api-definition-examples-table [id^="p0-api-definition-examples-table-open-"])
      )
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
    end

    defp move_button(direction, example),
      do: "#p0-api-definition-examples-table-move-#{direction}-#{example.id}"

    test "a lone example has no arrows", ctx do
      view = examples_view(ctx.conn, ctx)

      assert has_element?(view, "#p0-api-definition-examples-table-#{ctx.found.id}")
      refute has_element?(view, move_button("up", ctx.found))
      refute has_element?(view, move_button("down", ctx.found))
    end

    test "a writer moves an example with its arrows, off at the edges", ctx do
      # "absent" sorts first by key and lands last all the same.
      absent = example!(ctx, "absent")
      view = examples_view(ctx.conn, ctx)

      assert listed_keys(view) == ~w(found absent)

      assert has_element?(
               view,
               move_button("up", ctx.found) <>
                 ~s([disabled][aria-label="Move found up"][title="Move found up"])
             )

      assert has_element?(view, move_button("down", ctx.found) <> ":not([disabled])")
      assert has_element?(view, move_button("up", absent) <> ":not([disabled])")

      assert has_element?(
               view,
               move_button("down", absent) <> ~s([disabled][aria-label="Move absent down"])
             )

      view |> element(move_button("up", absent)) |> render_click()

      assert listed_keys(view) == ~w(absent found)
      assert has_element?(view, move_button("up", absent) <> "[disabled]")
      assert has_element?(view, move_button("down", ctx.found) <> "[disabled]")

      assert [%{key: "absent", position: 0}, %{key: "found", position: 1}] =
               examples(ctx.tenant, ctx.definition)

      view |> element(move_button("down", absent)) |> render_click()
      assert listed_keys(view) == ~w(found absent)
    end

    test "a move made elsewhere reaches the list", ctx do
      absent = example!(ctx, "absent")
      view = examples_view(ctx.conn, ctx)
      assert listed_keys(view) == ~w(found absent)

      # The broadcast a move makes, as the page hears it.
      assert {:ok, :moved} = ApiExamples.move(absent, :up, actor: ctx.user)
      _state = :sys.get_state(view.pid)

      assert listed_keys(view) == ~w(absent found)
    end

    test "a reader has no arrows", ctx do
      absent = example!(ctx, "absent")
      reader = create_user()
      create_membership(reader, ctx.tenant, "log_viewer")

      view = examples_view(log_in_user(build_conn(), reader), ctx)

      assert listed_keys(view) == ~w(found absent)
      refute has_element?(view, move_button("up", absent))
      refute has_element?(view, move_button("down", ctx.found))
    end

    test "the Drift sub-tab's example rows have the arrows too", ctx do
      absent = example!(ctx, "absent")
      view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))

      view |> element("#p0-api-definition-op-0-toggle") |> render_click()
      up = ~s([id$="-example-table-move-up-#{absent.id}"])
      assert has_element?(view, up <> ":not([disabled])")

      view |> element(up) |> render_click()
      assert has_element?(view, up <> "[disabled]")
      assert [%{key: "absent"}, %{key: "found"}] = examples(ctx.tenant, ctx.definition)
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
      # Opening the examples also opens the box's rows (`ClampBox.expand/1`),
      # or they could open below its cut.
      assert view |> element("##{flow}-api-examples-#{line}") |> render() =~ "data-expanded"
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

      example!(ctx, "missing")
      changed(view, ctx)
      assert has_element?(view, "##{flow}-api-examples-#{line}", "2 examples")
      assert has_element?(view, "##{flow}-api-example-list-#{line}", "missing")
    end

    test "the editor's Details column follows a new example too", ctx do
      pipeline = get_order_pipeline!(ctx)

      Ash.update!(ctx.user, %{default_editor_layout: "parallel"},
        action: :update_preferences,
        actor: ctx.user
      )

      line = "#{ctx.definition.id}-get-orders-id"
      view = mount_workbench(ctx.conn, "pipeline-flow:#{pipeline.id}")
      assert has_element?(view, "#p0-pipeline-editor-api-examples-#{line}", "1 example")

      example!(ctx, "missing")
      changed(view, ctx)
      assert has_element?(view, "#p0-pipeline-editor-api-examples-#{line}", "2 examples")
    end
  end

  defp example!(ctx, key) do
    {:ok, example} =
      ApiExample.create(
        %{
          tenant_id: ctx.tenant.id,
          api_definition_id: ctx.definition.id,
          operation: "GET /orders/{id}",
          key: key,
          source: "summary: An order that does not exist\n"
        },
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    example
  end

  # What a save broadcasts. The test's own call after its send is ordered
  # behind it, and the `send_update` the handler queues runs before the
  # next render, which goes through the client proxy and could overtake a
  # bare send.
  defp changed(view, ctx) do
    send(view.pid, {:api_definitions_changed, ctx.tenant.id})
    _state = :sys.get_state(view.pid)
    _html = render(view)
  end

  describe "Save as example" do
    test "an exchange's menu opens a new example of its operation, filled in", ctx do
      exchange =
        create_http_exchange(ctx.tenant, %{
          url: "https://#{@host}/orders/o-7?utm=x",
          request_headers: %{"authorization" => "Bearer secret", "user-agent" => "curl"},
          response_headers: %{"content-type" => "application/json"},
          response_text_body: ~s({"id":"o-7"}),
          response_storage_type: :inline_text,
          response_body_size: 12
        })

      view = mount_workbench(ctx.conn, "exchange:#{exchange.id}")
      menu = "#actions_dropdown_p0-wb-exchange-detail_#{exchange.id}"
      view |> element("#{menu} button[phx-click='save_as_example']") |> render_click()

      key = ExampleItem.key(ctx.tenant.id, {:new, ctx.definition.id, "GET /orders/{id}"})
      assert key in tab_keys(view)
      open(view, key)

      text = view |> element("#p0-api-example-body") |> render()
      assert text =~ "o-7"
      refute text =~ "secret"
      assert has_element?(view, "#p0-api-example-left-out", "header authorization (never taken)")
      assert has_element?(view, "#p0-api-example-left-out", "query parameter utm")
    end

    test "an exchange no definition covers says why", ctx do
      exchange = create_http_exchange(ctx.tenant, %{url: "https://elsewhere.example.test/x"})
      view = mount_workbench(ctx.conn, "exchange:#{exchange.id}")
      menu = "#actions_dropdown_p0-wb-exchange-detail_#{exchange.id}"

      view |> element("#{menu} button[phx-click='save_as_example']") |> render_click()

      assert_push_event(view, "notification", %{
        type: "error",
        message: "No API definition covers elsewhere.example.test"
      })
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

      # Expected: what the example lists, checked once a response is in.
      assert has_element?(
               view,
               "##{Workbench.item_dom_id(key)}-replay-expected-response-0",
               "200 · application/json"
             )

      refute has_element?(view, "##{Workbench.item_dom_id(key)}-replay-expected-checks")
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
