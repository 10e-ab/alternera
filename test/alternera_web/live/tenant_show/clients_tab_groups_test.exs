defmodule AlterneraWeb.TenantShow.ClientsTabGroupsTest do
  @moduledoc """
  The "Groups" field of the client tab, and the group
  badges the list shows for a client that has groups.

  `Client.groups` is what a pipeline's `client_group` condition matches.
  The field takes comma-separated names; the tab splits, trims, lower-cases,
  drops blanks and dedupes them, and the resource refuses a name in another
  form.

  The tab loads its rows via Task + send_update, so row assertions poll with
  `assert_eventually/1`.
  """

  use AlterneraWeb.ConnCase, async: true

  import AlterneraWeb.WorkbenchHelpers, only: [open_client: 3, save_client: 2]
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

  describe "the field" do
    test "create stores the parsed list, and the list shows a badge per group", %{
      conn: conn,
      tenant: tenant
    } do
      view = open_client(conn, tenant, :new)

      assert has_element?(view, "#p0-client-groups")
      assert has_element?(view, "#p0-client-access-form", "Client group condition")

      save_client(view, %{
        "display_name" => "Billing",
        "groups" => " Billing, partners ,, billing, ops.eu "
      })

      assert [user] = tenant_clients(tenant)
      assert user.groups == ["billing", "partners", "ops.eu"]

      view = open_tab(conn, tenant)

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
      view = open_client(conn, tenant, user)
      assert has_element?(view, "#p0-client-groups[value='billing, ops']")

      save_client(view, %{"groups" => "ops, Partners"})
      assert reload_user(user, tenant).groups == ["ops", "partners"]

      view = open_tab(conn, tenant)

      assert_eventually(fn ->
        assert has_element?(view, "#client-group-#{user.id}-partners")
      end)

      refute has_element?(view, "#client-group-#{user.id}-billing")
    end

    test "edit with an empty field clears the groups", %{conn: conn, tenant: tenant} do
      user = create_client(tenant, %{groups: ["billing"]})
      view = open_client(conn, tenant, user)
      save_client(view, %{"groups" => " , "})

      assert reload_user(user, tenant).groups == []
    end

    test "a refused name on create shows the error and stores nothing", %{
      conn: conn,
      tenant: tenant
    } do
      view = open_client(conn, tenant, :new)

      save_client(view, %{"display_name" => "Bad", "groups" => "billing, no spaces"})

      assert has_element?(
               view,
               "#p0-client-error",
               ~s("no spaces" is not a valid group name)
             )

      # The form keeps what was typed.
      assert has_element?(view, "#p0-client-groups[value='billing, no spaces']")
      assert tenant_clients(tenant) == []
    end

    test "a refused name on edit shows the error and keeps the stored groups", %{
      conn: conn,
      tenant: tenant
    } do
      user = create_client(tenant, %{groups: ["billing"]})
      view = open_client(conn, tenant, user)
      save_client(view, %{"groups" => "-leading-dash"})

      assert has_element?(
               view,
               "#p0-client-error",
               ~s("-leading-dash" is not a valid group name)
             )

      assert reload_user(user, tenant).groups == ["billing"]
    end
  end
end
