defmodule AlterneraProxyWeb.TenantShow.ProxyUsersTabPipelinesGrantTest do
  @moduledoc """
  The "Pipelines may act as this user" checkbox of the create and edit
  proxy-user modals, and the badge the list shows for a user that has it.

  The flag is `ProxyUser.pipelines_may_act_as`: a pipeline's Request step may
  call the forward side as that user. Only a tenant admin may change it (the
  resource policy refuses anyone else), so the box is shown to tenant admins
  only, and a save from a modal without it leaves the grant alone.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  require Ash.Query

  alias AlterneraProxy.Accounts.ProxyUser

  @hint "Lets a pipeline's Request step call the forward side as this user. " <>
          "Forward-side pipelines matched on this user add the called service's credentials."

  # The tenant page admits tenant admins only, so a test admin is mounted in
  # an isolated host, exactly as the page would pass it if one could reach it.
  defmodule HostLive do
    @moduledoc false
    use AlterneraProxyWeb, :live_view

    alias AlterneraProxyWeb.TenantShow.ProxyUsersTab

    @impl true
    def mount(_params, %{"tenant" => tenant, "user" => user}, socket) do
      {:ok, assign(socket, tenant: tenant, current_user: user)}
    end

    @impl true
    def render(assigns) do
      ~H"""
      <.live_component
        module={ProxyUsersTab}
        id="proxy-users-tab"
        tenant={@tenant}
        current_user={@current_user}
      />
      """
    end
  end

  setup %{conn: conn} do
    tenant = create_tenant()
    # create_user(current_tenant_id:) creates a tenant_admin membership.
    admin = create_user(%{current_tenant_id: tenant.id})

    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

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

  defp open_edit_modal(view, user) do
    assert_eventually(fn ->
      assert has_element?(view, "#edit-proxy-user-#{user.id}")
    end)

    view |> element("#edit-proxy-user-#{user.id}") |> render_click()
    assert has_element?(view, "form#edit-proxy-user-form")
  end

  test "create: the box is offered unticked, and ticking it stores the grant", %{
    conn: conn,
    tenant: tenant
  } do
    view = open_tab(conn, tenant)
    open_create_modal(view)

    assert has_element?(view, "#create_proxy_user_pipelines_may_act_as")
    refute has_element?(view, "#create_proxy_user_pipelines_may_act_as[checked]")

    assert has_element?(
             view,
             "label[for='create_proxy_user_pipelines_may_act_as']",
             "Pipelines may act as this user"
           )

    assert has_element?(view, "#create_proxy_user_pipelines_may_act_as_hint", @hint)

    view
    |> form("form#create-proxy-user-form", %{
      "create_proxy_user_form" => %{
        "display_name" => "Billing caller",
        "pipelines_may_act_as" => "true"
      }
    })
    |> render_submit()

    assert [user] = tenant_proxy_users(tenant)
    assert user.pipelines_may_act_as == true

    assert_eventually(fn ->
      assert has_element?(view, "#proxy-user-pipelines-grant-#{user.id}")
    end)
  end

  test "create: an unticked box stores false and the list shows no badge", %{
    conn: conn,
    tenant: tenant
  } do
    view = open_tab(conn, tenant)
    open_create_modal(view)

    view
    |> form("form#create-proxy-user-form", %{
      "create_proxy_user_form" => %{"display_name" => "Plain"}
    })
    |> render_submit()

    assert [user] = tenant_proxy_users(tenant)
    assert user.pipelines_may_act_as == false

    assert_eventually(fn -> assert has_element?(view, "#edit-proxy-user-#{user.id}") end)
    refute has_element?(view, "#proxy-user-pipelines-grant-#{user.id}")
  end

  test "edit: shows the stored value, and unticking clears it", %{conn: conn, tenant: tenant} do
    user = create_proxy_user(tenant, %{pipelines_may_act_as: true})
    view = open_tab(conn, tenant)

    open_edit_modal(view, user)
    assert has_element?(view, "#edit_proxy_user_pipelines_may_act_as[checked]")

    view
    |> form("form#edit-proxy-user-form", %{
      "edit_proxy_user_form" => %{"pipelines_may_act_as" => "false"}
    })
    |> render_submit()

    assert reload_user(user, tenant).pipelines_may_act_as == false
  end

  test "edit: ticking the box stores the grant", %{conn: conn, tenant: tenant} do
    user = create_proxy_user(tenant, %{})
    view = open_tab(conn, tenant)

    open_edit_modal(view, user)

    view
    |> form("form#edit-proxy-user-form", %{
      "edit_proxy_user_form" => %{"pipelines_may_act_as" => "true"}
    })
    |> render_submit()

    assert reload_user(user, tenant).pipelines_may_act_as == true
  end

  test "a test admin is not offered the box", %{tenant: tenant} do
    test_admin = create_user(%{})
    create_membership(test_admin, tenant, "test_admin")
    user = create_proxy_user(tenant, %{pipelines_may_act_as: true})

    {:ok, view, _html} =
      live_isolated(build_conn(), HostLive, session: %{"tenant" => tenant, "user" => test_admin})

    open_create_modal(view)
    refute has_element?(view, "#create_proxy_user_pipelines_may_act_as")

    open_edit_modal(view, user)
    refute has_element?(view, "#edit_proxy_user_pipelines_may_act_as")

    # A save from that modal leaves the grant alone.
    view
    |> form("form#edit-proxy-user-form", %{
      "edit_proxy_user_form" => %{"display_name" => "Renamed by a test admin"}
    })
    |> render_submit()

    reloaded = reload_user(user, tenant)
    assert reloaded.display_name == "Renamed by a test admin"
    assert reloaded.pipelines_may_act_as == true
  end
end
