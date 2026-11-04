defmodule AlterneraProxyWeb.TenantShow.ProxyUsersTabGroupsTest do
  @moduledoc """
  The "Groups" field of the create and edit proxy-user modals, and the group
  badges the list shows for a user that has groups.

  `ProxyUser.groups` is what a pipeline's `caller_group` condition matches.
  The field takes comma-separated names; the tab splits, trims, lower-cases,
  drops blanks and dedupes them, and the resource refuses a name in another
  form. Writing groups needs the `:client_auth` licence feature, so without
  it the field is not rendered and a save leaves stored groups alone.

  The tab loads its rows via Task + send_update, so row assertions poll with
  `assert_eventually/1`.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  require Ash.Query

  alias AlterneraProxy.Accounts.ProxyUser
  alias AlterneraProxy.Licensing

  setup %{conn: conn} do
    tenant = create_tenant()

    # create_user(current_tenant_id:) creates a tenant_admin membership.
    admin = create_user(%{current_tenant_id: tenant.id})

    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

  # Scoped to this test process and the LiveView it spawns, so the module
  # stays async.
  defp license_client_auth(on?),
    do: Licensing.put_test_override(:features, %{client_auth: on?})

  defp open_tab(conn, tenant) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=proxy")
    view
  end

  defp tenant_proxy_users(tenant) do
    ProxyUser
    |> Ash.Query.filter(tenant_id == ^tenant.id)
    |> Ash.read!(authorize?: false, tenant: tenant.id)
  end

  defp reload_user(user, tenant) do
    Ash.get!(ProxyUser, user.id, tenant: tenant.id, authorize?: false)
  end

  defp open_create_modal(view) do
    view |> element("#new-proxy-user") |> render_click()
    assert has_element?(view, "form#create-proxy-user-form")
  end

  defp submit_create(view, params) do
    view
    |> form("form#create-proxy-user-form", %{"create_proxy_user_form" => params})
    |> render_submit()
  end

  defp open_edit_modal(view, user) do
    assert_eventually(fn ->
      assert has_element?(view, "#edit-proxy-user-#{user.id}")
    end)

    view |> element("#edit-proxy-user-#{user.id}") |> render_click()
    assert has_element?(view, "form#edit-proxy-user-form")
  end

  defp submit_edit(view, params) do
    view
    |> form("form#edit-proxy-user-form", %{"edit_proxy_user_form" => params})
    |> render_submit()
  end

  describe "licensed" do
    setup do
      license_client_auth(true)
      :ok
    end

    test "create stores the parsed list, and the list shows a badge per group", %{
      conn: conn,
      tenant: tenant
    } do
      view = open_tab(conn, tenant)
      open_create_modal(view)

      assert has_element?(view, "#create_proxy_user_groups")
      assert has_element?(view, "#create_proxy_user_groups_hint", "Caller group")

      submit_create(view, %{
        "display_name" => "Billing",
        "groups" => " Billing, partners ,, billing, ops.eu "
      })

      assert [user] = tenant_proxy_users(tenant)
      assert user.groups == ["billing", "partners", "ops.eu"]

      assert_eventually(fn ->
        assert has_element?(view, "#proxy-user-groups-#{user.id}")
      end)

      for group <- ["billing", "partners", "ops.eu"] do
        # A name may hold a dot, so the id is matched as an attribute.
        assert has_element?(view, "[id='proxy-user-group-#{user.id}-#{group}']", group)
      end
    end

    test "a user without groups shows no group badges", %{conn: conn, tenant: tenant} do
      user = create_proxy_user(tenant, %{})
      view = open_tab(conn, tenant)

      assert_eventually(fn ->
        assert has_element?(view, "#edit-proxy-user-#{user.id}")
      end)

      refute has_element?(view, "#proxy-user-groups-#{user.id}")
    end

    test "edit prefills the stored groups and replaces them", %{conn: conn, tenant: tenant} do
      user = create_proxy_user(tenant, %{groups: ["billing", "ops"]})
      view = open_tab(conn, tenant)

      open_edit_modal(view, user)
      assert has_element?(view, "#edit_proxy_user_groups[value='billing, ops']")

      submit_edit(view, %{"groups" => "ops, Partners"})
      assert reload_user(user, tenant).groups == ["ops", "partners"]

      assert_eventually(fn ->
        assert has_element?(view, "#proxy-user-group-#{user.id}-partners")
      end)

      refute has_element?(view, "#proxy-user-group-#{user.id}-billing")
    end

    test "edit with an empty field clears the groups", %{conn: conn, tenant: tenant} do
      user = create_proxy_user(tenant, %{groups: ["billing"]})
      view = open_tab(conn, tenant)

      open_edit_modal(view, user)
      submit_edit(view, %{"groups" => " , "})

      assert reload_user(user, tenant).groups == []
    end

    test "a refused name on create shows the error and stores nothing", %{
      conn: conn,
      tenant: tenant
    } do
      view = open_tab(conn, tenant)
      open_create_modal(view)

      submit_create(view, %{"display_name" => "Bad", "groups" => "billing, no spaces"})

      assert has_element?(
               view,
               "#create-proxy-user-error",
               ~s("no spaces" is not a valid group name)
             )

      # The modal keeps what was typed.
      assert has_element?(view, "#create_proxy_user_groups[value='billing, no spaces']")
      assert tenant_proxy_users(tenant) == []
    end

    test "a refused name on edit shows the error and keeps the stored groups", %{
      conn: conn,
      tenant: tenant
    } do
      user = create_proxy_user(tenant, %{groups: ["billing"]})
      view = open_tab(conn, tenant)

      open_edit_modal(view, user)
      submit_edit(view, %{"groups" => "-leading-dash"})

      assert has_element?(
               view,
               "#edit-proxy-user-error",
               ~s("-leading-dash" is not a valid group name)
             )

      assert reload_user(user, tenant).groups == ["billing"]
    end
  end

  describe "unlicensed" do
    setup do
      license_client_auth(false)
      :ok
    end

    test "neither modal renders the field", %{conn: conn, tenant: tenant} do
      user = create_proxy_user(tenant, %{})
      view = open_tab(conn, tenant)

      open_create_modal(view)
      refute has_element?(view, "#create_proxy_user_groups_field")

      open_edit_modal(view, user)
      refute has_element?(view, "#edit_proxy_user_groups_field")
    end

    test "saving leaves stored groups unchanged, and the list still shows them", %{
      conn: conn,
      tenant: tenant
    } do
      user = create_proxy_user(tenant, %{groups: ["billing", "ops"]})
      view = open_tab(conn, tenant)

      open_edit_modal(view, user)
      refute has_element?(view, "#edit_proxy_user_groups")

      submit_edit(view, %{"display_name" => "Renamed"})

      reloaded = reload_user(user, tenant)
      assert reloaded.display_name == "Renamed"
      assert reloaded.groups == ["billing", "ops"]

      assert_eventually(fn ->
        assert has_element?(view, "#proxy-user-group-#{user.id}-billing")
      end)
    end

    test "a crafted groups param is ignored", %{conn: conn, tenant: tenant} do
      user = create_proxy_user(tenant, %{groups: ["billing"]})
      view = open_tab(conn, tenant)

      open_edit_modal(view, user)

      view
      |> element("form#edit-proxy-user-form")
      |> render_submit(%{"edit_proxy_user_form" => %{"display_name" => "X", "groups" => "ops"}})

      assert reload_user(user, tenant).groups == ["billing"]
    end
  end
end
