defmodule AlterneraWeb.WorkbenchApiDefinitionHistoryItemTest do
  @moduledoc """
  An API definition's version history as a Workbench tab
  (`Workbench.ApiDefinitionHistoryItem`): it lists the versions, an opened
  version lists the schemas that differ from it today with a Restore each,
  restoring a version brings back its document only, and a reader sees the
  versions without any Restore.

  As in `workbench_schema_history_item_test.exs`, the hook's events are
  pushed with `render_hook/3`.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]

  require Ash.Query

  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.Schema
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.ApiDefinitionHistoryItem
  alias AlterneraWeb.Workbench.ApiDefinitionItem
  alias AlterneraWeb.WorkbenchLive

  @order_v1 %{"type" => "object"}
  @order_v2 %{"type" => "object", "required" => ["id"]}

  defp document(version, paths) do
    %{
      "openapi" => "3.1.0",
      "info" => %{"title" => "Orders", "version" => version},
      "paths" => paths
    }
  end

  @ref %{"$ref" => "registry:orders/Order"}

  defp paths_v1,
    do: %{
      "/orders/{id}" => %{
        "get" => %{
          "responses" => %{
            "200" => %{
              "description" => "ok",
              "content" => %{"application/json" => %{"schema" => @ref}}
            }
          }
        }
      }
    }

  setup %{conn: conn} do
    raise_module_level(WorkbenchLive, :info)

    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    opts = [actor: user, tenant: tenant.id]

    # Saved as an import saves it, its definition following: the
    # definition's history starts with its own first version, not with a
    # schema library it took over.
    {:ok, schema} =
      Schema.create(
        %{tenant_id: tenant.id, name: "orders/Order", body: @order_v1},
        Keyword.put(opts, :context, %{definition_follows: true})
      )

    {:ok, definition} =
      ApiDefinition.create(
        %{
          tenant_id: tenant.id,
          name: "Orders",
          namespace: "orders",
          hosts: ["orders.example.com"],
          document: document("1", paths_v1())
        },
        opts
      )

    # The schema changes after the first version, and the document too.
    {:ok, schema} = Schema.update(schema, %{body: @order_v2}, opts)

    {:ok, definition} =
      ApiDefinition.update(
        definition,
        %{document: document("2", paths_v1()), description: "Second"},
        opts
      )

    {:ok,
     conn: log_in_user(conn, user),
     tenant: tenant,
     user: user,
     schema: schema,
     definition: definition}
  end

  defp mount_workbench(conn, key) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
    render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
    render_hook(view, "open", %{"item" => key})
    view
  end

  defp create_version(ctx) do
    [create] =
      ApiDefinition.Version
      |> Ash.Query.filter(
        version_source_id == ^ctx.definition.id and version_action_type == :create
      )
      |> Ash.read!(tenant: ctx.tenant.id, authorize?: false)

    create
  end

  defp open_version(view, version) do
    view
    |> element("button[phx-click='toggle_expand'][phx-value-version-id='#{version.id}']")
    |> render_click()
  end

  test "lists the versions, with the editor's Edit", ctx do
    key = ApiDefinitionHistoryItem.key(ctx.tenant.id, ctx.definition.id)
    view = mount_workbench(ctx.conn, key)

    assert has_element?(view, "#workbench-tab-0-select", "History · Orders")
    item = "#" <> Workbench.item_dom_id(key)
    assert has_element?(view, "#{item} #wb-api-definition-history-#{ctx.definition.id}")

    assert has_element?(
             view,
             ~s(#workbench-api-definition-history-edit[data-workbench-open="#{ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id)}"])
           )
  end

  test "an opened version lists the schemas that differ, each restored on its own", ctx do
    create = create_version(ctx)

    view =
      mount_workbench(ctx.conn, ApiDefinitionHistoryItem.key(ctx.tenant.id, ctx.definition.id))

    open_version(view, create)

    row = "#api-definition-version-#{create.id}-schema-orders-Order"
    assert has_element?(view, row, "revision 1 then, 2 now")

    view |> element("#{row} button[phx-click=restore_schema]") |> render_click()

    restored = Ash.get!(Schema, ctx.schema.id, tenant: ctx.tenant.id, authorize?: false)
    assert restored.body == @order_v1
    # A restore is a save of its own: the revision moves on.
    assert restored.revision == 3

    # The body is as it was then, so it no longer differs.
    refute has_element?(view, row)
    assert has_element?(view, "#api-definition-version-#{create.id}-schemas-same")
  end

  test "a deleted schema is listed and its Restore creates it again", ctx do
    create = create_version(ctx)

    # The definition stops referring to it, so it can be deleted.
    {:ok, _definition} =
      ApiDefinition.update(ctx.definition, %{document: document("3", %{})},
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    :ok = Schema.destroy(ctx.schema, actor: ctx.user, tenant: ctx.tenant.id)

    view =
      mount_workbench(ctx.conn, ApiDefinitionHistoryItem.key(ctx.tenant.id, ctx.definition.id))

    open_version(view, create)

    row = "#api-definition-version-#{create.id}-schema-orders-Order"
    assert has_element?(view, row, "deleted since")
    view |> element("#{row} button[phx-click=restore_schema]") |> render_click()

    assert {:ok, %Schema{body: @order_v1}} =
             Schema.get_by_name(ctx.tenant.id, "orders/Order",
               actor: ctx.user,
               tenant: ctx.tenant.id
             )
  end

  test "restoring a version brings back its document only", ctx do
    create = create_version(ctx)

    view =
      mount_workbench(ctx.conn, ApiDefinitionHistoryItem.key(ctx.tenant.id, ctx.definition.id))

    open_version(view, create)

    view
    |> element("button[phx-click='restore_version'][phx-value-version-id='#{create.id}']")
    |> render_click()

    restored =
      Ash.get!(ApiDefinition, ctx.definition.id, tenant: ctx.tenant.id, authorize?: false)

    assert restored.document == document("1", paths_v1())
    assert restored.name == "Orders"
    # The settings stay: the description the first version did not have.
    assert restored.description == "Second"
    assert restored.revision == 3

    # The schemas are not restored with it.
    schema = Ash.get!(Schema, ctx.schema.id, tenant: ctx.tenant.id, authorize?: false)
    assert schema.body == @order_v2
  end

  test "a reader sees the versions without Restore", ctx do
    reader = create_user()
    create_membership(reader, ctx.tenant, "log_viewer")
    create = create_version(ctx)

    view =
      mount_workbench(
        log_in_user(build_conn(), reader),
        ApiDefinitionHistoryItem.key(ctx.tenant.id, ctx.definition.id)
      )

    assert has_element?(view, "#wb-api-definition-history-#{ctx.definition.id}")
    refute has_element?(view, "#workbench-api-definition-history-edit")

    open_version(view, create)

    assert has_element?(view, "#api-definition-version-#{create.id}-schema-orders-Order")
    refute has_element?(view, "button[phx-click='restore_version']")
    refute has_element?(view, "button[phx-click='restore_schema']")
  end

  test "has a page of its own", ctx do
    key = ApiDefinitionHistoryItem.key(ctx.tenant.id, ctx.definition.id)
    {:ok, view, _html} = live(ctx.conn, Workbench.item_path(key))

    assert has_element?(view, "#item-page-title", "History · Orders")

    assert has_element?(
             view,
             "#item-page #page-wb-api-definition-history-#{ctx.definition.id}"
           )
  end
end
