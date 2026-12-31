defmodule AlterneraWeb.WorkbenchSchemaHistoryItemTest do
  @moduledoc """
  A stored JSON Schema's version history as a Workbench tab
  (`Workbench.SchemaHistoryItem`): the schema editor's footer and the rows
  of its API definition's Schemas sub-tab open it, the tab lists the versions and restores one
  (the body comes back, the name stays, the revision moves on), and a
  reader who may not write sees the versions without Restore.

  As in `workbench_pipeline_history_item_test.exs`, the hook's events are
  pushed with `render_hook/3`.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]

  require Ash.Query

  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.ApiDefinitions
  alias Alternera.Pipelines.Schema
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.ApiDefinitionItem
  alias AlterneraWeb.Workbench.SchemaHistoryItem
  alias AlterneraWeb.Workbench.SchemaItem
  alias AlterneraWeb.WorkbenchLive

  @v1 %{"type" => "object", "required" => ["id"]}
  @v2 %{"type" => "object", "required" => ["id", "total"]}

  setup %{conn: conn} do
    raise_module_level(WorkbenchLive, :info)

    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    {:ok, schema} =
      Schema.create(%{tenant_id: tenant.id, name: "orders/Order", body: @v1},
        actor: user,
        tenant: tenant.id
      )

    {:ok, schema} =
      Schema.update(schema, %{body: @v2, description: "Two fields"},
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

  defp create_version(ctx) do
    [create] =
      Schema.Version
      |> Ash.Query.filter(version_source_id == ^ctx.schema.id and version_action_type == :create)
      |> Ash.read!(tenant: ctx.tenant.id, authorize?: false)

    create
  end

  test "the editor's History sub-tab shows it, and the definition's Schemas rows open it", ctx do
    key = SchemaHistoryItem.key(ctx.tenant.id, ctx.schema.id)
    view = mount_workbench(ctx.conn, SchemaItem.key(ctx.tenant.id, ctx.schema.id))

    refute has_element?(view, "#wb-schema-history")

    view
    |> element("#p0-pipelines-schema-tabs button[phx-value-tab=history]")
    |> render_click()

    # Embedded: the versions in the editor, which is the only Workbench tab.
    assert has_element?(view, "#p0-pipelines-schema-history [id='#{key}-embedded']")
    refute has_element?(view, "#p0-pipelines-schema-form")

    {:ok, definition} =
      ApiDefinition.get_by_name(ctx.tenant.id, ApiDefinitions.namespace_of(ctx.schema.name),
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    # The definition only holds schemas, so its tab opens on them.
    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, definition.id))

    assert has_element?(
             view,
             ~s(#p0-api-definition-schema-history-#{ctx.schema.id}[data-workbench-open="#{key}"])
           )
  end

  test "lists the versions and restores one", ctx do
    create = create_version(ctx)
    key = SchemaHistoryItem.key(ctx.tenant.id, ctx.schema.id)
    view = mount_workbench(ctx.conn, key)

    assert has_element?(view, "#workbench-tab-0-select", "History · orders/Order")
    item = "#" <> Workbench.item_dom_id(key)
    assert has_element?(view, "#{item} #wb-schema-history-#{ctx.schema.id}")

    assert has_element?(
             view,
             ~s(#workbench-schema-history-edit[data-workbench-open="#{SchemaItem.key(ctx.tenant.id, ctx.schema.id)}"])
           )

    view
    |> element("button[phx-click='toggle_expand'][phx-value-version-id='#{create.id}']")
    |> render_click()

    view
    |> element("button[phx-click='restore_version'][phx-value-version-id='#{create.id}']")
    |> render_click()

    restored = Ash.get!(Schema, ctx.schema.id, tenant: ctx.tenant.id, authorize?: false)
    assert restored.body == @v1
    assert restored.name == "orders/Order"
    assert restored.description == nil
    # A restore is a save of its own: the body changed, so the revision moves on.
    assert restored.revision == 3
    assert has_element?(view, "#workbench-tab-0-select", "History · orders/Order")
  end

  test "a reader sees the versions without Restore", ctx do
    reader = create_user()
    create_membership(reader, ctx.tenant, "log_viewer")
    create = create_version(ctx)

    key = SchemaHistoryItem.key(ctx.tenant.id, ctx.schema.id)
    view = mount_workbench(log_in_user(build_conn(), reader), key)

    assert has_element?(view, "#wb-schema-history-#{ctx.schema.id}")
    refute has_element?(view, "#workbench-schema-history-edit")

    view
    |> element("button[phx-click='toggle_expand'][phx-value-version-id='#{create.id}']")
    |> render_click()

    refute has_element?(view, "button[phx-click='restore_version']")
  end

  test "the page restores a version and says so", ctx do
    create = create_version(ctx)
    key = SchemaHistoryItem.key(ctx.tenant.id, ctx.schema.id)
    path = Workbench.item_path(key)

    assert path == "/pipelines/schemas/#{ctx.schema.id}/history?tenant_id=#{ctx.tenant.id}"
    {:ok, view, _html} = live(ctx.conn, path)
    assert has_element?(view, "#item-page #page-wb-schema-history-#{ctx.schema.id}")

    view
    |> element("button[phx-click='toggle_expand'][phx-value-version-id='#{create.id}']")
    |> render_click()

    view
    |> element("button[phx-click='restore_version'][phx-value-version-id='#{create.id}']")
    |> render_click()

    assert render(view) =~ "Schema orders/Order restored"
    assert Ash.get!(Schema, ctx.schema.id, tenant: ctx.tenant.id, authorize?: false).body == @v1
  end
end
