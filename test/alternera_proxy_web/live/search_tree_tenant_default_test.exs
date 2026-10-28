defmodule AlterneraProxyWeb.SearchTreeTenantDefaultTest do
  @moduledoc """
  The tenant's Search default Organize by (Tree views settings) replaces the
  target's own default on a bare visit, keeping only the keys the target
  can group by. The URL leaves out exactly that effective default, so a
  grouping equal to the target's built-in pair must now be written out:
  otherwise a reload would open with the tenant's keys instead.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.SettingsCache

  setup %{conn: conn} do
    tenant = create_tenant()

    tenant
    |> Ash.Changeset.for_update(:update_tree_views, %{
      default_search_organize_by: ["status", "nope", "host"]
    })
    |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(
      tenant.id,
      Ash.get!(Tenant, tenant.id, authorize?: false)
    )

    user = create_user(%{current_tenant_id: tenant.id, timezone: "UTC"})
    {:ok, conn: log_in_user(conn, user)}
  end

  defp pills(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#search-group-by-keys [id^='search-remove-group-key-']")
    |> LazyHTML.attribute("phx-value-key")
  end

  test "a bare visit groups by the tenant's keys the target knows", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/search?search_view=tree")
    assert pills(view) == ["status", "host"]
  end

  test "the URL's own grouping still wins", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/search?search_view=tree&search_group_by=method")
    assert pills(view) == ["method"]
  end

  test "the target's built-in pair is written to the URL", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/search?search_view=tree&search_group_by=host,path")
    assert pills(view) == ["host", "path"]

    render_click(view, "remove_group_key", %{"key" => "path"})
    assert assert_patch(view) =~ "search_group_by=host"

    render_click(view, "add_group_key", %{"key" => "path"})
    assert assert_patch(view) =~ "search_group_by=host%2Cpath"
  end
end
