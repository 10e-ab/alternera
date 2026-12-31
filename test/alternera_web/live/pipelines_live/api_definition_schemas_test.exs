defmodule AlterneraWeb.PipelinesLive.ApiDefinitionSchemasTest do
  @moduledoc """
  Registry schemas where they live now that an API definition owns the
  schemas under its namespace (the Schemas tab is gone):

    * the definition's Workbench tab (`Workbench.ApiDefinitionItem`) has a
      Schemas sub-tab listing them, with labels, revision and what uses
      each; a row opens the schema's tab, New schema opens a new schema's
      tab with the namespace fixed, and Delete is refused while the schema
      is in use;
    * a definition that only holds schemas opens on that sub-tab;
    * the APIs tab counts each definition's schemas, says "schemas only"
      where such a definition's hosts would be, and lists the schemas no
      definition owns;
    * `pipelines_tab=schemas` lands on the APIs tab.
  """
  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]

  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Schema
  alias Alternera.Repo
  alias AlterneraWeb.Workbench.ApiDefinitionItem
  alias AlterneraWeb.Workbench.SchemaItem
  alias AlterneraWeb.WorkbenchLive

  @apis_path "/pipelines?pipelines_tab=apis"
  @order %{"type" => "object", "required" => ["id"]}

  setup %{conn: conn} do
    raise_module_level(WorkbenchLive, :info)

    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    {:ok, shop} =
      ApiDefinition.create(
        %{
          tenant_id: tenant.id,
          name: "Shop",
          namespace: "shop",
          hosts: ["shop.example.com"],
          document: %{
            "openapi" => "3.1.0",
            "info" => %{"title" => "Shop", "version" => "1"},
            "paths" => %{
              "/orders" => %{"get" => %{"responses" => %{"200" => %{"description" => "ok"}}}}
            }
          }
        },
        actor: user,
        tenant: tenant.id
      )

    {:ok, conn: log_in_user(conn, user), tenant: tenant, user: user, shop: shop}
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

  # A name without a namespace, as stored before names took one: only raw
  # SQL can still write it.
  defp legacy_schema!(ctx, name) do
    Repo.query!(
      "INSERT INTO pipeline_schemas (tenant_id, name, body, source, revision)
       VALUES ($1, $2, '{}'::jsonb, '{}', 1)",
      [Ecto.UUID.dump!(ctx.tenant.id), name]
    )

    {:ok, schema} =
      Schema.get_by_name(ctx.tenant.id, name, actor: ctx.user, tenant: ctx.tenant.id)

    schema
  end

  defp definition_named(ctx, name) do
    {:ok, definition} =
      ApiDefinition.get_by_name(ctx.tenant.id, name, actor: ctx.user, tenant: ctx.tenant.id)

    definition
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

  defp mount_workbench(conn, key) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
    render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
    render_hook(view, "open", %{"item" => key})
    view
  end

  defp open_schemas(ctx, definition) do
    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, definition.id))

    view
    |> element("#p0-api-definition-tabs button[phx-value-tab=schemas]")
    |> render_click()

    view
  end

  defp tab_keys(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#workbench-tabs [data-workbench-tab]")
    |> LazyHTML.attribute("data-workbench-tab")
  end

  describe "the definition's Schemas sub-tab" do
    test "lists the schemas directly under the namespace with labels, revision and uses",
         ctx do
      line = schema!(ctx, "shop/Line", @order, %{description: "One order line"})

      order =
        schema!(ctx, "shop/Order", %{"items" => %{"$ref" => "registry:shop/Line"}}, %{
          labels: %{"team" => "orders"}
        })

      nested = schema!(ctx, "shop/sub/Deep")
      pipeline_using!(ctx, "shop/Order")

      view = open_schemas(ctx, ctx.shop)

      assert has_element?(
               view,
               "#p0-api-definition-schemas a[data-help-topic=api_definition_schemas]"
             )

      assert has_element?(view, "#p0-api-definition-schema-open-#{line.id}", "Line")
      refute has_element?(view, "#p0-api-definition-schema-open-#{line.id}", "shop/")
      assert has_element?(view, "#p0-api-definition-schema-#{line.id}", "One order line")
      assert has_element?(view, "#p0-api-definition-schema-revision-#{line.id}", "1")
      assert has_element?(view, "#p0-api-definition-schema-uses-#{line.id}", "shop/Order")
      assert has_element?(view, "#p0-api-definition-schema-uses-#{order.id} a", "Orders")
      assert has_element?(view, "#p0-api-definition-schema-labels-#{order.id}", "team:")
      assert has_element?(view, "#p0-api-definition-schema-labels-#{order.id}", "orders")
      # `shop/sub/Deep` is the `shop/sub` namespace's, not this one's.
      refute has_element?(view, "#p0-api-definition-schema-#{nested.id}")
    end

    test "a row opens the schema's tab", ctx do
      order = schema!(ctx, "shop/Order")
      view = open_schemas(ctx, ctx.shop)

      key = SchemaItem.key(ctx.tenant.id, order.id)
      row = "#p0-api-definition-schema-open-#{order.id}"
      assert has_element?(view, ~s(a#{row}[data-workbench-open="#{key}"]))
    end

    test "New schema opens a new schema under the namespace, typed by its short name", ctx do
      view = open_schemas(ctx, ctx.shop)
      assert has_element?(view, "#p0-api-definition-schemas-empty")

      new_key = SchemaItem.key(ctx.tenant.id, {:new, "shop"})
      new = "#p0-api-definition-schemas-new"
      assert has_element?(view, ~s(a#{new}[data-workbench-open="#{new_key}"]))
      render_hook(view, "open", %{"item" => new_key})

      assert new_key in tab_keys(view)
      assert has_element?(view, "#p0-pipelines-schema-namespace", "shop/")

      view
      |> form("#p0-pipelines-schema-form", %{"schema" => %{"name" => "Order"}})
      |> render_change()

      assert has_element?(view, "#p0-pipelines-schema-ref", "registry:shop/Order")

      view
      |> form("#p0-pipelines-schema-form", %{
        "schema" => %{"name" => "Order", "source" => Jason.encode!(@order)}
      })
      |> render_submit()

      assert {:ok, %Schema{} = schema} =
               Schema.get_by_name(ctx.tenant.id, "shop/Order",
                 actor: ctx.user,
                 tenant: ctx.tenant.id
               )

      assert schema.body == @order
      assert SchemaItem.key(ctx.tenant.id, schema.id) in tab_keys(view)
      refute new_key in tab_keys(view)
      # The schema's tab names its definition.
      assert has_element?(
               view,
               ~s(#p0-pipelines-schema-owner-link[data-workbench-open="#{ApiDefinitionItem.key(ctx.tenant.id, ctx.shop.id)}"]),
               "Shop"
             )

      # The definition's tab heard the write and lists it.
      view |> element("#workbench-tab-0-select") |> render_click()

      assert has_element?(view, "#p0-api-definition-schema-open-#{schema.id}", "Order")
    end

    test "Delete removes a schema nothing uses, and is refused while one is in use", ctx do
      free = schema!(ctx, "shop/Free")
      used = schema!(ctx, "shop/Used")
      pipeline_using!(ctx, "shop/Used")

      view = open_schemas(ctx, ctx.shop)

      view |> element("#p0-api-definition-schema-delete-#{free.id}") |> render_click()

      assert {:ok, nil} =
               Schema.get_by_name(ctx.tenant.id, "shop/Free",
                 actor: ctx.user,
                 tenant: ctx.tenant.id
               )

      refute has_element?(view, "#p0-api-definition-schema-#{free.id}")

      view |> element("#p0-api-definition-schema-delete-#{used.id}") |> render_click()

      assert has_element?(
               view,
               "#p0-api-definition-schemas-error-text",
               "is in use by Orders (step"
             )

      assert {:ok, %Schema{}} =
               Schema.get_by_name(ctx.tenant.id, "shop/Used",
                 actor: ctx.user,
                 tenant: ctx.tenant.id
               )

      assert has_element?(view, "#p0-api-definition-schema-#{used.id}")
    end

    test "a definition that only holds schemas opens on them", ctx do
      order = schema!(ctx, "common/Money")
      common = definition_named(ctx, "common")

      view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, common.id))

      assert has_element?(view, "#p0-api-definition-schema-open-#{order.id}", "Money")
      assert has_element?(view, "#p0-api-definition-hosts-summary", "schemas only")

      # One with operations keeps Drift.
      view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.shop.id))
      assert has_element?(view, "#p0-api-definition-drift")
      refute has_element?(view, "#p0-api-definition-schemas")
    end
  end

  describe "the schema's tab" do
    test "names a legacy schema as not in a definition", ctx do
      plain = legacy_schema!(ctx, "Plain")
      view = mount_workbench(ctx.conn, SchemaItem.key(ctx.tenant.id, plain.id))

      assert has_element?(view, "#p0-pipelines-schema-owner-none")
      refute has_element?(view, "#p0-pipelines-schema-owner-link")
    end
  end

  describe "the APIs tab" do
    test "counts each definition's schemas and says schemas only for a schema library", ctx do
      schema!(ctx, "shop/Order")
      schema!(ctx, "shop/Line")
      schema!(ctx, "shop/sub/Deep")
      schema!(ctx, "common/Money")
      common = definition_named(ctx, "common")

      {:ok, view, _html} = live(ctx.conn, @apis_path)

      assert has_element?(view, "#pipelines-api-schemas-#{ctx.shop.id}", "2")
      assert has_element?(view, "#pipelines-api-schemas-#{common.id}", "1")
      assert has_element?(view, "#pipelines-api-schemas-only-#{common.id}", "schemas only")
      refute has_element?(view, "#pipelines-api-schemas-only-#{ctx.shop.id}")
      assert has_element?(view, "#pipelines-api-hosts-#{ctx.shop.id}", "shop.example.com")
      refute has_element?(view, "#pipelines-apis-loose-schemas")
    end

    test "lists the schemas without a namespace, each opening its tab", ctx do
      plain = legacy_schema!(ctx, "Plain")

      {:ok, view, _html} = live(ctx.conn, @apis_path)

      assert has_element?(view, "#pipelines-apis-loose-schemas", "Schemas not in a definition")

      assert has_element?(
               view,
               ~s(#pipelines-apis-loose-schema-open-#{plain.id}[data-workbench-open="#{SchemaItem.key(ctx.tenant.id, plain.id)}"]),
               "Plain"
             )
    end

    test "a schema written anywhere updates the counts", ctx do
      {:ok, view, _html} = live(ctx.conn, @apis_path)
      assert has_element?(view, "#pipelines-api-schemas-#{ctx.shop.id}", "0")

      schema!(ctx, "shop/Order")

      assert_eventually(fn ->
        assert has_element?(view, "#pipelines-api-schemas-#{ctx.shop.id}", "1")
      end)
    end

    test "the old Schemas tab's address lands on the APIs tab", ctx do
      {:ok, view, _html} =
        live(ctx.conn, "/pipelines?pipelines_tab=schemas&schemas_view=table")

      assert has_element?(view, "#pipelines-apis-tab")
      refute has_element?(view, "#pipelines-tabs [phx-value-tab=schemas]")

      # A patch made while the view mounts travels in the join reply, which
      # `assert_patch/2` does not see; a patch on the mounted page shows the
      # address it rewrites to.
      render_patch(view, "/pipelines?pipelines_tab=schemas&schemas_view=table")
      assert_patch(view, "/pipelines?pipelines_tab=apis")
      assert has_element?(view, "#pipelines-apis-tab")
    end
  end
end
