defmodule AlterneraProxyWeb.PipelinesLive.SchemasTabTest do
  @moduledoc """
  The Schemas tab of the Pipelines page (`/pipelines?pipelines_tab=schemas`,
  `PipelinesLive.SchemasTab`): the list with what uses each schema, creating
  and editing a schema's YAML text in the modal form, a text that is not
  YAML, and
  deleting a schema, refused while a step refers to it; labels edited in the
  form and shown in the list, and the Tree view grouping by label keys (the
  Tests list's) beside the Table, both kept in the URL.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Schema

  @tab_path "/pipelines?pipelines_tab=schemas"
  @order %{"type" => "object", "required" => ["id"]}

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    {:ok, conn: log_in_user(conn, user), tenant: tenant, user: user}
  end

  defp schema!(ctx, name, body \\ @order, attrs \\ %{}) do
    {:ok, schema} =
      Schema.create(
        Map.merge(%{tenant_id: ctx.tenant.id, name: name, body: body}, attrs),
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    schema
  end

  defp pipeline_using!(ctx, name) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: ctx.tenant.id,
        name: "Orders",
        host_pattern: "orders.example.com",
        priority: 100,
        before: [
          %{
            "id" => "check",
            "plugin" => "validate",
            "settings" => %{"schema" => %{"$ref" => "registry:#{name}"}}
          }
        ],
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      tenant: ctx.tenant.id,
      actor: ctx.user
    )
    |> Ash.create!(tenant: ctx.tenant.id)
  end

  defp reload(ctx, schema),
    do: Schema.get_by_name(ctx.tenant.id, schema.name, actor: ctx.user, tenant: ctx.tenant.id)

  test "is a tab of the Pipelines page, with its help link and an empty state", ctx do
    {:ok, view, _html} = live(ctx.conn, @tab_path)

    assert has_element?(view, "#pipelines-tabs [phx-value-tab=schemas]")
    assert has_element?(view, "#pipelines-schemas-tab a[data-help-topic=pipeline_schemas]")
    assert has_element?(view, "#pipelines-schemas-empty")
    assert has_element?(view, "#pipelines-schemas-new")
  end

  test "lists a schema with its revision and what uses it", ctx do
    line = schema!(ctx, "orders/Line", @order, %{description: "One order line"})
    order = schema!(ctx, "orders/Order", %{"items" => %{"$ref" => "registry:orders/Line"}})
    pipeline_using!(ctx, "orders/Order")

    {:ok, view, _html} = live(ctx.conn, @tab_path)

    assert has_element?(view, "#pipelines-schema-#{line.id}", "orders/Line")
    assert has_element?(view, "#pipelines-schema-#{line.id}", "One order line")
    assert has_element?(view, "#pipelines-schema-revision-#{line.id}", "1")
    assert has_element?(view, "#pipelines-schema-uses-#{line.id}", "orders/Order")
    assert has_element?(view, "#pipelines-schema-uses-#{order.id} a", "Orders")
    assert has_element?(view, "#pipelines-schema-uses-#{order.id}", "check")
  end

  test "creates a schema through the form", ctx do
    {:ok, view, _html} = live(ctx.conn, @tab_path)

    view |> element("#pipelines-schemas-new") |> render_click()
    assert has_element?(view, "#pipelines-schema-form")
    assert has_element?(view, "#pipelines-schema-form textarea", "draft/2020-12")
    # The modal keeps the editor's own box.
    refute has_element?(view, "#pipelines-schema-body[data-fill]")

    view
    |> form("#pipelines-schema-form", schema: %{name: "orders/Order"})
    |> render_change()

    assert has_element?(view, "#pipelines-schema-ref", "registry:orders/Order")

    view
    |> form("#pipelines-schema-form",
      schema: %{
        name: "orders/Order",
        description: "An order",
        source: Jason.encode!(@order)
      }
    )
    |> render_submit()

    assert {:ok, %Schema{} = schema} =
             Schema.get_by_name(ctx.tenant.id, "orders/Order",
               actor: ctx.user,
               tenant: ctx.tenant.id
             )

    assert schema.body == @order
    assert schema.description == "An order"
    refute has_element?(view, "#pipelines-schema-form")
    assert has_element?(view, "#pipelines-schema-#{schema.id}", "orders/Order")
  end

  test "a text that is not YAML, or not a map, is an error at the editor", ctx do
    {:ok, view, _html} = live(ctx.conn, @tab_path)

    view |> element("#pipelines-schemas-new") |> render_click()
    assert has_element?(view, "#pipelines-schema-body[data-language=json_schema_yaml]")
    refute has_element?(view, "#pipelines-schema-body-format")

    view
    |> form("#pipelines-schema-form", schema: %{name: "Order", source: "type: [object\n"})
    |> render_change()

    # Marked in the editor as it is typed.
    assert_push_event(view, "lua_editor:diagnostics", %{
      id: "pipelines-schema-body",
      diagnostics: [%{severity: "error"}]
    })

    view
    |> form("#pipelines-schema-form", schema: %{name: "Order", source: "type: [object\n"})
    |> render_submit()

    assert has_element?(view, "#pipelines-schema-body-block", "is not YAML")
    assert has_element?(view, "#pipelines-schema-body.alternera-input-error")
    assert has_element?(view, "#pipelines-schema-form")

    view
    |> form("#pipelines-schema-form", schema: %{name: "Order", source: "- 1\n- 2\n"})
    |> render_submit()

    assert has_element?(view, "#pipelines-schema-body-block", "must be a YAML map")

    assert {:ok, nil} =
             Schema.get_by_name(ctx.tenant.id, "Order", actor: ctx.user, tenant: ctx.tenant.id)
  end

  test "a refused save shows the resource's error under its field", ctx do
    {:ok, view, _html} = live(ctx.conn, @tab_path)

    view |> element("#pipelines-schemas-new") |> render_click()

    view
    |> form("#pipelines-schema-form",
      schema: %{name: "Order", source: "$ref: registry:Missing\n"}
    )
    |> render_submit()

    assert has_element?(view, "#pipelines-schema-form", "Missing")
    assert has_element?(view, "#pipelines-schema-form")
  end

  test "editing the text keeps it as written and bumps the revision", ctx do
    schema = schema!(ctx, "Order")
    {:ok, view, _html} = live(ctx.conn, @tab_path)

    view |> element("#pipelines-schema-edit-#{schema.id}") |> render_click()
    assert has_element?(view, "#pipelines-schema-form-name", "Order")
    refute has_element?(view, "#pipelines-schema-form input[name='schema[name]']")

    view
    |> form("#pipelines-schema-form",
      schema: %{description: "", source: "# Any object\ntype: object\n"}
    )
    |> render_submit()

    assert {:ok,
            %Schema{
              revision: 2,
              body: %{"type" => "object"},
              source: "# Any object\ntype: object\n"
            }} =
             reload(ctx, schema)

    assert has_element?(view, "#pipelines-schema-revision-#{schema.id}", "2")
  end

  test "deletes a schema nothing uses", ctx do
    schema = schema!(ctx, "Order")
    {:ok, view, _html} = live(ctx.conn, @tab_path)

    view |> element("#pipelines-schema-delete-#{schema.id}") |> render_click()

    assert {:ok, nil} = reload(ctx, schema)
    refute has_element?(view, "#pipelines-schema-#{schema.id}")
    assert has_element?(view, "#pipelines-schemas-empty")
  end

  test "a delete of a schema in use shows the refusal", ctx do
    schema = schema!(ctx, "Order")
    pipeline_using!(ctx, "Order")
    {:ok, view, _html} = live(ctx.conn, @tab_path)

    view |> element("#pipelines-schema-delete-#{schema.id}") |> render_click()

    assert has_element?(view, "#pipelines-schemas-error-text", "is in use by Orders (step")
    assert {:ok, %Schema{}} = reload(ctx, schema)
    assert has_element?(view, "#pipelines-schema-#{schema.id}")

    # A save afterwards toasts and clears the refusal.
    view |> element("#pipelines-schema-edit-#{schema.id}") |> render_click()

    view
    |> form("#pipelines-schema-form", schema: %{description: "Orders"})
    |> render_submit()

    assert_push_event(view, "notification", %{type: "success", message: "Schema Order saved"})
    refute has_element?(view, "#pipelines-schemas-error")
  end

  describe "labels" do
    test "are added in the form and saved with a new schema", ctx do
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      view |> element("#pipelines-schemas-new") |> render_click()

      view
      |> form("#pipelines-schema-form", new_label: %{key: "team", value: "orders"})
      |> render_change()

      view |> element("#pipelines-schema-add-label") |> render_click()
      assert has_element?(view, "#pipelines-schema-label-0 label", "team:")

      # A pair left in the new row goes with the save.
      view
      |> form("#pipelines-schema-form",
        schema: %{name: "orders/Order", source: Jason.encode!(@order)},
        new_label: %{key: "env", value: "prod"}
      )
      |> render_submit()

      assert {:ok, %Schema{labels: labels}} =
               Schema.get_by_name(ctx.tenant.id, "orders/Order",
                 actor: ctx.user,
                 tenant: ctx.tenant.id
               )

      assert labels == %{"team" => "orders", "env" => "prod"}
    end

    test "are changed and removed when a schema is edited", ctx do
      schema = schema!(ctx, "Order", @order, %{labels: %{"team" => "orders", "env" => "dev"}})
      {:ok, view, _html} = live(ctx.conn, @tab_path <> "&schemas_view=table")

      view |> element("#pipelines-schema-edit-#{schema.id}") |> render_click()

      # Rows in key order: env, team.
      assert has_element?(view, "#pipelines-schema-label-value-0[value=dev]")
      view |> element("#pipelines-schema-label-remove-1") |> render_click()
      refute has_element?(view, "#pipelines-schema-label-1")

      view
      |> form("#pipelines-schema-form", label_values: %{"0" => "prod"})
      |> render_submit()

      assert {:ok, %Schema{labels: %{"env" => "prod"} = labels}} = reload(ctx, schema)
      assert map_size(labels) == 1
    end

    test "a refused label shows under the labels", ctx do
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      view |> element("#pipelines-schemas-new") |> render_click()

      view
      |> form("#pipelines-schema-form",
        schema: %{name: "Order", source: Jason.encode!(@order)},
        new_label: %{key: "team", value: String.duplicate("x", 101)}
      )
      |> render_submit()

      assert has_element?(view, "#pipelines-schema-labels", "up to 100 characters")
      assert {:ok, nil} = reload(ctx, %{name: "Order"})
    end

    test "show as pills in the table", ctx do
      schema = schema!(ctx, "Order", @order, %{labels: %{"team" => "orders"}})
      {:ok, view, _html} = live(ctx.conn, @tab_path <> "&schemas_view=table")

      assert has_element?(view, "#pipelines-schemas-table")
      assert has_element?(view, "#pipelines-schema-labels-#{schema.id}", "team:")
      assert has_element?(view, "#pipelines-schema-labels-#{schema.id}", "orders")
    end
  end

  describe "Tree and Table" do
    setup ctx do
      orders =
        schema!(ctx, "orders/Order", @order, %{labels: %{"team" => "orders", "tier" => "gold"}})

      billing = schema!(ctx, "billing/Invoice", @order, %{labels: %{"team" => "billing"}})
      plain = schema!(ctx, "Plain")

      %{orders: orders, billing: billing, plain: plain}
    end

    test "the tree groups by the first label key in order, schemas without it last", ctx do
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      assert has_element?(view, "#pipelines-schemas-tree")
      assert has_element?(view, "#pipelines-schemas-group-key-team")
      refute has_element?(view, "#pipelines-schemas-table")

      # Groups in value order, then "(no team)"; all closed.
      assert has_element?(view, "#pipelines-schemas-tree-group-toggle-0", "billing")
      assert has_element?(view, "#pipelines-schemas-tree-group-toggle-1", "orders")
      assert has_element?(view, "#pipelines-schemas-tree-group-toggle-2", "(no team)")
      refute has_element?(view, "#pipelines-schema-#{ctx.orders.id}")

      view |> element("#pipelines-schemas-tree-group-toggle-1") |> render_click()
      assert_patch(view)

      assert has_element?(view, "#pipelines-schema-#{ctx.orders.id}", "orders/Order")
      assert has_element?(view, "#pipelines-schema-revision-#{ctx.orders.id}", "revision 1")
      # The labels it is grouped by are not repeated on the row.
      assert has_element?(view, "#pipelines-schema-labels-#{ctx.orders.id}", "tier:")
      refute has_element?(view, "#pipelines-schema-labels-#{ctx.orders.id}", "team:")
      assert has_element?(view, "#pipelines-schema-edit-#{ctx.orders.id}")
      refute has_element?(view, "#pipelines-schema-#{ctx.billing.id}")

      view |> element("#pipelines-schemas-collapse-all") |> render_click()
      refute has_element?(view, "#pipelines-schema-#{ctx.orders.id}")
    end

    test "grouping levels are added, reordered and removed", ctx do
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      view
      |> form("#pipelines-schemas-add-group-key-form", key: "tier")
      |> render_change()

      assert has_element?(view, "#pipelines-schemas-group-key-tier")
      assert assert_patch(view) =~ "schemas_group_by=team%2Ctier"

      # The drag hook pushes to the page, which hands it to the tab.
      render_hook(view, "reorder_group_keys", %{"from" => 1, "to" => 0})
      assert has_element?(view, "#pipelines-schemas-tree-group-toggle-0", "gold")
      assert assert_patch(view) =~ "schemas_group_by=tier%2Cteam"

      view
      |> element("#pipelines-schemas-group-key-tier button")
      |> render_click()

      view
      |> element("#pipelines-schemas-group-key-team button")
      |> render_click()

      # No grouping: every schema is a row.
      assert has_element?(view, "#pipelines-schema-#{ctx.plain.id}")
      assert has_element?(view, "#pipelines-schema-#{ctx.billing.id}")
    end

    test "switching to the Table shows every schema and is kept in the URL", ctx do
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      view |> element("#pipelines-schemas-view-table") |> render_click()

      assert has_element?(view, "#pipelines-schemas-table")
      refute has_element?(view, "#pipelines-schemas-tree")
      assert has_element?(view, "#pipelines-schema-#{ctx.plain.id}")
      assert has_element?(view, "#pipelines-schema-labels-#{ctx.orders.id}", "team:")

      path = assert_patch(view)
      assert path =~ "schemas_view=table"

      {:ok, view, _html} = live(ctx.conn, path)
      assert has_element?(view, "#pipelines-schemas-table")

      view |> element("#pipelines-schemas-view-tree") |> render_click()
      assert has_element?(view, "#pipelines-schemas-tree")
    end
  end
end
