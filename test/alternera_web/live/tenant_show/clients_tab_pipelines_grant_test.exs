defmodule AlterneraWeb.TenantShow.ClientsTabPipelinesGrantTest do
  @moduledoc """
  The "Pipelines may act as this client" switch of the client tab, and the badge the list shows for a client that has it.

  The flag is `Client.pipelines_may_act_as`: a pipeline's Request step may
  call the forward side as that client. Only a tenant admin may change it (the
  resource policy refuses anyone else), so the box is shown to tenant admins
  only, and a save from a form without it leaves the grant alone.
  """

  use AlterneraWeb.ConnCase, async: true

  import AlterneraWeb.WorkbenchHelpers, only: [open_client: 3, save_client: 2]
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  require Ash.Query

  alias Alternera.Accounts.Client

  @hint "A pipeline's Request step may call the forward side as this client."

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

  test "create: the box is offered unticked, and ticking it stores the grant", %{
    conn: conn,
    tenant: tenant
  } do
    view = open_client(conn, tenant, :new)

    assert has_element?(view, "#p0-client-pipelines-may-act-as")
    refute has_element?(view, "#p0-client-pipelines-may-act-as[checked]")

    assert has_element?(
             view,
             "label[for='p0-client-pipelines-may-act-as']",
             "Pipelines may act as this client"
           )

    assert has_element?(view, "#p0-client-pipelines-may-act-as-hint", @hint)

    save_client(view, %{
      "display_name" => "Billing caller",
      "pipelines_may_act_as" => "true"
    })

    assert [user] = tenant_clients(tenant)
    assert user.pipelines_may_act_as == true

    view = open_tab(conn, tenant)

    assert_eventually(fn ->
      assert has_element?(view, "#client-pipelines-grant-#{user.id}")
    end)
  end

  test "create: an unticked box stores false and the list shows no badge", %{
    conn: conn,
    tenant: tenant
  } do
    view = open_client(conn, tenant, :new)

    save_client(view, %{"display_name" => "Plain"})

    assert [user] = tenant_clients(tenant)
    assert user.pipelines_may_act_as == false

    view = open_tab(conn, tenant)

    assert_eventually(fn -> assert has_element?(view, "#edit-client-#{user.id}") end)
    refute has_element?(view, "#client-pipelines-grant-#{user.id}")
  end

  test "edit: shows the stored value, and unticking clears it", %{conn: conn, tenant: tenant} do
    user = create_client(tenant, %{pipelines_may_act_as: true})
    view = open_client(conn, tenant, user)
    assert has_element?(view, "#p0-client-pipelines-may-act-as[checked]")

    save_client(view, %{"pipelines_may_act_as" => "false"})

    assert reload_user(user, tenant).pipelines_may_act_as == false
  end

  test "edit: ticking the box stores the grant", %{conn: conn, tenant: tenant} do
    user = create_client(tenant, %{})
    view = open_client(conn, tenant, user)

    save_client(view, %{"pipelines_may_act_as" => "true"})

    assert reload_user(user, tenant).pipelines_may_act_as == true
  end

  test "a developer is not offered the box", %{tenant: tenant} do
    developer = create_user(%{})
    create_membership(developer, tenant, "developer")
    user = create_client(tenant, %{pipelines_may_act_as: true})

    conn = log_in_user(build_conn(), developer)
    view = open_client(conn, tenant, :new)
    refute has_element?(view, "#p0-client-pipelines-may-act-as")

    view = open_client(conn, tenant, user)
    refute has_element?(view, "#p0-client-pipelines-may-act-as")

    # A save from that tab leaves the grant alone.
    save_client(view, %{"display_name" => "Renamed by a developer"})

    reloaded = reload_user(user, tenant)
    assert reloaded.display_name == "Renamed by a developer"
    assert reloaded.pipelines_may_act_as == true
  end
end
