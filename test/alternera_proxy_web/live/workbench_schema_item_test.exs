defmodule AlterneraProxyWeb.WorkbenchSchemaItemTest do
  @moduledoc """
  A stored JSON Schema's editor as a Workbench tab (`Workbench.SchemaItem`):
  it edits and saves the schema with its labels, creates one from
  `schema:<tenant>:new` and takes the saved schema's key, shows a refused
  save under its field, asks before closing over unsaved changes and
  deletes the schema. Its API definition's Schemas sub-tab opens it from a
  row and from New, and a write anywhere reloads that sub-tab's list; the
  tab names the definition that owns the schema.

  As in `workbench_reverse_site_item_test.exs`, the hook's events are
  pushed with `render_hook/3`.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.Schema
  alias AlterneraProxyWeb.Workbench
  alias AlterneraProxyWeb.Workbench.ApiDefinitionItem
  alias AlterneraProxyWeb.Workbench.SchemaItem
  alias AlterneraProxyWeb.WorkbenchLive

  @order %{"type" => "object", "required" => ["id"]}

  setup %{conn: conn} do
    set_feature_flag(:workbench_enabled, true)
    raise_module_level(WorkbenchLive, :info)

    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    {:ok, schema} =
      Schema.create(
        %{
          tenant_id: tenant.id,
          name: "orders/Order",
          body: @order,
          labels: %{"team" => "orders"}
        },
        actor: user,
        tenant: tenant.id
      )

    {:ok, conn: log_in_user(conn, user), tenant: tenant, user: user, schema: schema}
  end

  defp mount_workbench(conn, key) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
    render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
    render_hook(view, "open", %{"item" => key})
    view
  end

  defp change(view, params) do
    view
    |> form("#p0-pipelines-schema-form", params)
    |> render_change()
  end

  defp by_name(ctx, name),
    do: Schema.get_by_name(ctx.tenant.id, name, actor: ctx.user, tenant: ctx.tenant.id)

  test "edits a schema and its labels and saves it", %{schema: schema} = ctx do
    view = mount_workbench(ctx.conn, SchemaItem.key(ctx.tenant.id, schema.id))

    assert has_element?(view, "#workbench-tab-0-select", "orders/Order")
    assert has_element?(view, "#p0-pipelines-schema-revision", "revision 1")
    assert has_element?(view, "#p0-pipelines-schema-ref", "registry:orders/Order")
    refute has_element?(view, "#wb-schema-discard:not([disabled])")

    change(view, %{
      "schema" => %{"description" => "An order"},
      "label_values" => %{"0" => "billing"},
      "new_label" => %{"key" => "env", "value" => "prod"}
    })

    assert has_element?(view, "#wb-schema-discard:not([disabled])")
    view |> element("#p0-pipelines-schema-add-label") |> render_click()
    assert has_element?(view, "#p0-pipelines-schema-label-0 label", "env:")

    view |> element("#wb-schema-save") |> render_click()

    assert {:ok, %Schema{} = saved} = by_name(ctx, "orders/Order")
    assert saved.description == "An order"
    assert saved.labels == %{"team" => "billing", "env" => "prod"}
    refute has_element?(view, "#wb-schema-discard:not([disabled])")
  end

  test "a History restore keeps unsaved edits and says so", %{schema: schema} = ctx do
    view = mount_workbench(ctx.conn, SchemaItem.key(ctx.tenant.id, schema.id))
    change(view, %{"schema" => %{"description" => "Mine"}})

    # What the embedded VersionHistory sends when a restore went through.
    send(view.pid, {:version_restored, schema.id})

    assert has_element?(view, "#p0-pipelines-schema-form-error", "unsaved changes are kept")
    assert has_element?(view, "#wb-schema-discard:not([disabled])")
  end

  test "a save made elsewhere since the tab opened refuses its save; Discard loads it",
       %{schema: schema} = ctx do
    view = mount_workbench(ctx.conn, SchemaItem.key(ctx.tenant.id, schema.id))

    {:ok, _elsewhere} =
      Schema.update(schema, %{description: "Saved elsewhere"},
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    change(view, %{"schema" => %{"description" => "Mine"}})
    view |> element("#wb-schema-save") |> render_click()

    assert has_element?(view, "#p0-pipelines-schema-form-error", "saved elsewhere")
    assert {:ok, %Schema{description: "Saved elsewhere"}} = by_name(ctx, "orders/Order")

    view |> element("#wb-schema-discard") |> render_click()

    assert has_element?(
             view,
             ~s(#p0-pipelines-schema-description[value="Saved elsewhere"])
           )

    refute has_element?(view, "#p0-pipelines-schema-form-error")

    # Saved from what it now holds, the change goes through.
    change(view, %{"schema" => %{"description" => "Mine"}})
    view |> element("#wb-schema-save") |> render_click()
    assert {:ok, %Schema{description: "Mine"}} = by_name(ctx, "orders/Order")
  end

  describe "after an assistant turn that wrote" do
    defp assistant_wrote(view, tenant_id) do
      send(view.pid, {:assistant_wrote, tenant_id})
      render(view)
    end

    test "a tab with no unsaved changes is read again", %{schema: schema} = ctx do
      view = mount_workbench(ctx.conn, SchemaItem.key(ctx.tenant.id, schema.id))

      {:ok, _elsewhere} =
        Schema.update(schema, %{description: "Saved by the assistant"},
          actor: ctx.user,
          tenant: ctx.tenant.id
        )

      # Another tenant's write leaves it.
      assistant_wrote(view, Ecto.UUID.generate())

      refute has_element?(
               view,
               ~s(#p0-pipelines-schema-description[value="Saved by the assistant"])
             )

      assistant_wrote(view, ctx.tenant.id)

      assert has_element?(
               view,
               ~s(#p0-pipelines-schema-description[value="Saved by the assistant"])
             )

      # Saved from what it now holds, the tab's save is not refused.
      change(view, %{"schema" => %{"description" => "Mine"}})
      view |> element("#wb-schema-save") |> render_click()
      refute has_element?(view, "#p0-pipelines-schema-form-error")
      assert {:ok, %Schema{description: "Mine"}} = by_name(ctx, "orders/Order")
    end

    test "a tab with unsaved changes keeps them", %{schema: schema} = ctx do
      view = mount_workbench(ctx.conn, SchemaItem.key(ctx.tenant.id, schema.id))
      change(view, %{"schema" => %{"description" => "Mine"}})

      {:ok, _elsewhere} =
        Schema.update(schema, %{description: "Saved by the assistant"},
          actor: ctx.user,
          tenant: ctx.tenant.id
        )

      assistant_wrote(view, ctx.tenant.id)

      assert has_element?(view, ~s(#p0-pipelines-schema-description[value="Mine"]))
    end
  end

  test "the text's code editor takes the pane's ids and edits YAML", ctx do
    view = mount_workbench(ctx.conn, SchemaItem.key(ctx.tenant.id, ctx.schema.id))

    assert has_element?(
             view,
             "#p0-pipelines-schema-body[data-editor-parent=p0-pipelines-schema-body-cm]" <>
               "[data-labelled-by=p0-pipelines-schema-body-label]" <>
               "[data-language=json_schema_yaml][data-paste-json=convert_json]"
           )

    assert has_element?(view, "#p0-pipelines-schema-body-cm")
    # It fills the tab's height.
    assert has_element?(view, "[data-schema-fill] #p0-pipelines-schema-body[data-fill=true]")
    # Format sends the text to the server, whose answer the editor shows.
    assert has_element?(view, "#p0-pipelines-schema-body-format", "Format")

    assert has_element?(
             view,
             "#p0-pipelines-schema-body[data-format-yaml=format_yaml]" <>
               "[data-format-error=p0-pipelines-schema-body-format-error]" <>
               "[data-format-changed=p0-pipelines-schema-body-format-changed]" <>
               "[data-format-failed=p0-pipelines-schema-body-format-failed]"
           )

    assert has_element?(view, "#p0-pipelines-schema-body-format-error[hidden]")
    # The saved schema's text, as YAML.
    assert has_element?(view, "#p0-pipelines-schema-body", "type: object")
  end

  test "a new schema starts from a YAML starter", ctx do
    view = mount_workbench(ctx.conn, SchemaItem.key(ctx.tenant.id, :new))

    assert has_element?(
             view,
             "#p0-pipelines-schema-body",
             "$schema: https://json-schema.org/draft/2020-12/schema"
           )
  end

  test "saving keeps the YAML as written, comments included", %{schema: schema} = ctx do
    view = mount_workbench(ctx.conn, SchemaItem.key(ctx.tenant.id, schema.id))
    text = "# An order\ntype: object # always\nrequired:\n  - id\n"

    change(view, %{"schema" => %{"source" => text}})
    view |> element("#wb-schema-save") |> render_click()

    assert {:ok, %Schema{source: ^text, body: @order}} = by_name(ctx, "orders/Order")
    # Saved, so nothing is unsaved: Close does not ask.
    view |> element("#workbench-close") |> render_click()
    refute has_element?(view, "#wb-schema-close-question")
  end

  test "a text that does not read is marked in the editor as it is typed", ctx do
    view = mount_workbench(ctx.conn, SchemaItem.key(ctx.tenant.id, ctx.schema.id))

    change(view, %{"schema" => %{"source" => "type: object\nproperties: [\n"}})

    assert_push_event(view, "lua_editor:diagnostics", %{
      id: "p0-pipelines-schema-body",
      diagnostics: [%{line: _, severity: "error", message: _}]
    })

    change(view, %{"schema" => %{"source" => "type: string\n"}})
    assert_push_event(view, "lua_editor:diagnostics", %{diagnostics: []})

    # A key written twice deeper down: the save would refuse it.
    change(view, %{
      "schema" => %{"source" => "type: object\nproperties:\n  id: {}\n  id: {}\n"}
    })

    assert_push_event(view, "lua_editor:diagnostics", %{
      diagnostics: [
        %{line: 4, severity: "error", message: "the key \"id\" is written twice" <> _}
      ]
    })
  end

  test "pasted JSON comes back as YAML, keys in the JSON's order", ctx do
    key = SchemaItem.key(ctx.tenant.id, ctx.schema.id)
    view = mount_workbench(ctx.conn, key)
    # The hook pushes to the component its textarea is in.
    item = with_target(view, "#" <> Workbench.item_dom_id(key))

    json =
      ~s({"type": "object", "properties": {"b": {"type": "string"}, "200": {"type": "integer"}}})

    render_hook(item, "convert_json", %{"text" => json})

    assert_reply(view, %{yaml: yaml})

    assert yaml ==
             "type: object\nproperties:\n  b:\n    type: string\n  '200':\n    type: integer\n"

    render_hook(item, "convert_json", %{"text" => "{nope"})
    assert_reply(view, %{error: _message})
  end

  test "Format answers the text formatted, comments kept, or why not", ctx do
    key = SchemaItem.key(ctx.tenant.id, ctx.schema.id)
    view = mount_workbench(ctx.conn, key)
    item = with_target(view, "#" <> Workbench.item_dom_id(key))

    render_hook(item, "format_yaml", %{"text" => "# An order\ntype:   object\nrequired:\n- id\n"})
    assert_reply(view, %{text: "# An order\ntype: object\nrequired:\n  - id\n"})

    render_hook(item, "format_yaml", %{"text" => "type: [object\n"})
    assert_reply(view, %{error: "invalid"})
  end

  test "creates a schema and takes its key", ctx do
    view = mount_workbench(ctx.conn, SchemaItem.key(ctx.tenant.id, :new))

    assert has_element?(view, "#workbench-tab-0-select", "New schema")
    refute has_element?(view, "#wb-schema-delete")

    change(view, %{
      "schema" => %{"name" => "orders/Line", "source" => Jason.encode!(@order)},
      "new_label" => %{"key" => "team", "value" => "orders"}
    })

    assert has_element?(view, "#p0-pipelines-schema-ref", "registry:orders/Line")

    # The pair left in the new row goes with the save.
    view |> element("#wb-schema-save") |> render_click()

    assert {:ok, %Schema{} = created} = by_name(ctx, "orders/Line")
    assert created.body == @order
    # JSON given as the text is kept as YAML.
    refute String.starts_with?(created.source, "{")
    assert created.labels == %{"team" => "orders"}
    assert has_element?(view, "#workbench-tab-0-select", "orders/Line")

    assert has_element?(
             view,
             "#" <> Workbench.item_dom_id(SchemaItem.key(ctx.tenant.id, created.id))
           )
  end

  test "a refused save shows the error under its field", ctx do
    view = mount_workbench(ctx.conn, SchemaItem.key(ctx.tenant.id, :new))

    change(view, %{"schema" => %{"name" => "Broken", "source" => "type: [object\n"}})
    view |> element("#wb-schema-save") |> render_click()

    assert has_element?(view, "#p0-pipelines-schema-body-block", "is not YAML")
    assert {:ok, nil} = by_name(ctx, "Broken")

    change(view, %{
      "schema" => %{"name" => "Broken", "source" => "$ref: registry:Missing\n"}
    })

    view |> element("#wb-schema-save") |> render_click()

    assert has_element?(view, "#p0-pipelines-schema-form", "Missing")
    assert has_element?(view, "#workbench-tab-0-select", "New schema")
    assert {:ok, nil} = by_name(ctx, "Broken")
  end

  test "Close asks first over unsaved changes", %{schema: schema} = ctx do
    view = mount_workbench(ctx.conn, SchemaItem.key(ctx.tenant.id, schema.id))

    change(view, %{"schema" => %{"description" => "Changed"}})

    view |> element("#workbench-close") |> render_click()
    assert has_element?(view, "#wb-schema-close-question")

    view |> element("#wb-schema-keep-editing") |> render_click()
    refute has_element?(view, "#wb-schema-close-question")

    view |> element("#workbench-close") |> render_click()
    view |> element("#wb-schema-discard-close") |> render_click()

    refute has_element?(view, "#workbench-tab-0-select")
    assert {:ok, %Schema{description: nil}} = by_name(ctx, "orders/Order")
  end

  test "Delete removes the schema and closes the tab", %{schema: schema} = ctx do
    view = mount_workbench(ctx.conn, SchemaItem.key(ctx.tenant.id, schema.id))

    view |> element("#wb-schema-delete") |> render_click()

    assert {:ok, nil} = by_name(ctx, "orders/Order")
    refute has_element?(view, "#workbench-tab-0-select")
  end

  test "a key for another tenant's schema does not open", %{schema: schema} = ctx do
    other = create_tenant()
    view = mount_workbench(ctx.conn, SchemaItem.key(other.id, schema.id))

    refute has_element?(view, "#workbench-tab-0-select")
  end

  test "the definition's Schemas sub-tab opens the editor for a row and for New",
       %{schema: schema} = ctx do
    {:ok, definition} =
      ApiDefinition.get_by_name(ctx.tenant.id, "orders", actor: ctx.user, tenant: ctx.tenant.id)

    # A definition that only holds schemas opens on them.
    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, definition.id))

    view |> element("#p0-api-definition-schema-open-#{schema.id}") |> render_click()
    assert SchemaItem.key(ctx.tenant.id, schema.id) in tab_keys(view)

    view |> element("#workbench-tab-0-select") |> render_click()
    view |> element("#p0-api-definition-schemas-new") |> render_click()
    assert SchemaItem.key(ctx.tenant.id, {:new, "orders"}) in tab_keys(view)
  end

  test "a write by any writer reloads the definition's Schemas sub-tab", ctx do
    {:ok, definition} =
      ApiDefinition.get_by_name(ctx.tenant.id, "orders", actor: ctx.user, tenant: ctx.tenant.id)

    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, definition.id))

    # Written as the MCP tools or an import write: the resource tells the
    # Workbench (`SchemaRegistry.saved/1`), no page of its own involved.
    {:ok, line} =
      Schema.create(%{tenant_id: ctx.tenant.id, name: "orders/Line", body: @order},
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    assert_eventually(fn ->
      assert has_element?(view, "#p0-api-definition-schema-#{line.id}")
    end)

    :ok = Schema.destroy(line, actor: ctx.user, tenant: ctx.tenant.id)

    assert_eventually(fn ->
      refute has_element?(view, "#p0-api-definition-schema-#{line.id}")
    end)
  end

  test "names the API definition that owns it", %{schema: schema} = ctx do
    {:ok, definition} =
      ApiDefinition.get_by_name(ctx.tenant.id, "orders", actor: ctx.user, tenant: ctx.tenant.id)

    view = mount_workbench(ctx.conn, SchemaItem.key(ctx.tenant.id, schema.id))

    assert has_element?(
             view,
             ~s(#p0-pipelines-schema-owner-link[data-workbench-open="#{ApiDefinitionItem.key(ctx.tenant.id, definition.id)}"]),
             "orders"
           )
  end

  defp tab_keys(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#workbench-tabs [data-workbench-tab]")
    |> LazyHTML.attribute("data-workbench-tab")
  end
end
