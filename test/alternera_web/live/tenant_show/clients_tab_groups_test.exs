defmodule AlterneraWeb.TenantShow.ClientsTabGroupsTest do
  @moduledoc """
  The "Groups" field of the create and edit client modals, and the group
  badges the list shows for a client that has groups.

  `Client.groups` is what a pipeline's `client_group` condition matches.
  The field takes comma-separated names; the tab splits, trims, lower-cases,
  drops blanks and dedupes them, and the resource refuses a name in another
  form.

  The tab loads its rows via Task + send_update, so row assertions poll with
  `assert_eventually/1`.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  require Ash.Query

  alias Alternera.Accounts.Client

  setup %{conn: conn} do
    tenant = create_tenant()

    # create_user(current_tenant_id:) creates a tenant_admin membership.
    admin = create_user(%{current_tenant_id: tenant.id})

    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

  defp open_tab(conn, tenant) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=clients")
    view
  end

  defp tenant_clients(tenant) do
    Client
    |> Ash.Query.filter(tenant_id == ^tenant.id)
    |> Ash.read!(authorize?: false, tenant: tenant.id)
  end

  defp reload_user(user, tenant) do
    Ash.get!(Client, user.id, tenant: tenant.id, authorize?: false)
  end

  defp open_create_modal(view) do
    view |> element("#new-client") |> render_click()
    assert has_element?(view, "form#create-client-form")
  end

  defp submit_create(view, params) do
    view
    |> form("form#create-client-form", %{"create_client_form" => params})
    |> render_submit()
  end

  defp open_edit_modal(view, user) do
    assert_eventually(fn ->
      assert has_element?(view, "#edit-client-#{user.id}")
    end)

    view |> element("#edit-client-#{user.id}") |> render_click()
    assert has_element?(view, "form#edit-client-form")
  end

  defp submit_edit(view, params) do
    view
    |> form("form#edit-client-form", %{"edit_client_form" => params})
    |> render_submit()
  end

  describe "the field" do
    test "create stores the parsed list, and the list shows a badge per group", %{
      conn: conn,
      tenant: tenant
    } do
      view = open_tab(conn, tenant)
      open_create_modal(view)

      assert has_element?(view, "#create_client_groups")
      assert has_element?(view, "#create_client_groups_hint", "Client group")

      submit_create(view, %{
        "display_name" => "Billing",
        "groups" => " Billing, partners ,, billing, ops.eu "
      })

      assert [user] = tenant_clients(tenant)
      assert user.groups == ["billing", "partners", "ops.eu"]

      assert_eventually(fn ->
        assert has_element?(view, "#client-groups-#{user.id}")
      end)

      for group <- ["billing", "partners", "ops.eu"] do
        # A name may hold a dot, so the id is matched as an attribute.
        assert has_element?(view, "[id='client-group-#{user.id}-#{group}']", group)
      end
    end

    test "a client without groups shows no group badges", %{conn: conn, tenant: tenant} do
      user = create_client(tenant, %{})
      view = open_tab(conn, tenant)

      assert_eventually(fn ->
        assert has_element?(view, "#edit-client-#{user.id}")
      end)

      refute has_element?(view, "#client-groups-#{user.id}")
    end

    test "edit prefills the stored groups and replaces them", %{conn: conn, tenant: tenant} do
      user = create_client(tenant, %{groups: ["billing", "ops"]})
      view = open_tab(conn, tenant)

      open_edit_modal(view, user)
      assert has_element?(view, "#edit_client_groups[value='billing, ops']")

      submit_edit(view, %{"groups" => "ops, Partners"})
      assert reload_user(user, tenant).groups == ["ops", "partners"]

      assert_eventually(fn ->
        assert has_element?(view, "#client-group-#{user.id}-partners")
      end)

      refute has_element?(view, "#client-group-#{user.id}-billing")
    end

    test "edit with an empty field clears the groups", %{conn: conn, tenant: tenant} do
      user = create_client(tenant, %{groups: ["billing"]})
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
               "#create-client-error",
               ~s("no spaces" is not a valid group name)
             )

      # The modal keeps what was typed.
      assert has_element?(view, "#create_client_groups[value='billing, no spaces']")
      assert tenant_clients(tenant) == []
    end

    test "a refused name on edit shows the error and keeps the stored groups", %{
      conn: conn,
      tenant: tenant
    } do
      user = create_client(tenant, %{groups: ["billing"]})
      view = open_tab(conn, tenant)

      open_edit_modal(view, user)
      submit_edit(view, %{"groups" => "-leading-dash"})

      assert has_element?(
               view,
               "#edit-client-error",
               ~s("-leading-dash" is not a valid group name)
             )

      assert reload_user(user, tenant).groups == ["billing"]
    end
  end
end
