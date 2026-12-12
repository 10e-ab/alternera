defmodule AlterneraWeb.TenantShow.ClientsTabPipelinesGrantTest do
  @moduledoc """
  The "Pipelines may act as this client" checkbox of the create and edit
  client modals, and the badge the list shows for a client that has it.

  The flag is `Client.pipelines_may_act_as`: a pipeline's Request step may
  call the forward side as that client. Only a tenant admin may change it (the
  resource policy refuses anyone else), so the box is shown to tenant admins
  only, and a save from a modal without it leaves the grant alone.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  require Ash.Query

  alias Alternera.Accounts.Client

  @hint "Lets a pipeline's Request step call the forward side as this client. " <>
          "Forward-side pipelines matched on this client add the called service's credentials."

  # The tenant page admits tenant admins only, so a test admin is mounted in
  # an isolated host, exactly as the page would pass it if one could reach it.
  defmodule HostLive do
    @moduledoc false
    use AlterneraWeb, :live_view

    alias AlterneraWeb.TenantShow.ClientsTab

    @impl true
    def mount(_params, %{"tenant" => tenant, "user" => user}, socket) do
      {:ok, assign(socket, tenant: tenant, current_user: user)}
    end

    @impl true
    def render(assigns) do
      ~H"""
      <.live_component
        module={ClientsTab}
        id="clients-tab"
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

  defp open_edit_modal(view, user) do
    assert_eventually(fn ->
      assert has_element?(view, "#edit-client-#{user.id}")
    end)

    view |> element("#edit-client-#{user.id}") |> render_click()
    assert has_element?(view, "form#edit-client-form")
  end

  test "create: the box is offered unticked, and ticking it stores the grant", %{
    conn: conn,
    tenant: tenant
  } do
    view = open_tab(conn, tenant)
    open_create_modal(view)

    assert has_element?(view, "#create_client_pipelines_may_act_as")
    refute has_element?(view, "#create_client_pipelines_may_act_as[checked]")

    assert has_element?(
             view,
             "label[for='create_client_pipelines_may_act_as']",
             "Pipelines may act as this client"
           )

    assert has_element?(view, "#create_client_pipelines_may_act_as_hint", @hint)

    view
    |> form("form#create-client-form", %{
      "create_client_form" => %{
        "display_name" => "Billing caller",
        "pipelines_may_act_as" => "true"
      }
    })
    |> render_submit()

    assert [user] = tenant_clients(tenant)
    assert user.pipelines_may_act_as == true

    assert_eventually(fn ->
      assert has_element?(view, "#client-pipelines-grant-#{user.id}")
    end)
  end

  test "create: an unticked box stores false and the list shows no badge", %{
    conn: conn,
    tenant: tenant
  } do
    view = open_tab(conn, tenant)
    open_create_modal(view)

    view
    |> form("form#create-client-form", %{
      "create_client_form" => %{"display_name" => "Plain"}
    })
    |> render_submit()

    assert [user] = tenant_clients(tenant)
    assert user.pipelines_may_act_as == false

    assert_eventually(fn -> assert has_element?(view, "#edit-client-#{user.id}") end)
    refute has_element?(view, "#client-pipelines-grant-#{user.id}")
  end

  test "edit: shows the stored value, and unticking clears it", %{conn: conn, tenant: tenant} do
    user = create_client(tenant, %{pipelines_may_act_as: true})
    view = open_tab(conn, tenant)

    open_edit_modal(view, user)
    assert has_element?(view, "#edit_client_pipelines_may_act_as[checked]")

    view
    |> form("form#edit-client-form", %{
      "edit_client_form" => %{"pipelines_may_act_as" => "false"}
    })
    |> render_submit()

    assert reload_user(user, tenant).pipelines_may_act_as == false
  end

  test "edit: ticking the box stores the grant", %{conn: conn, tenant: tenant} do
    user = create_client(tenant, %{})
    view = open_tab(conn, tenant)

    open_edit_modal(view, user)

    view
    |> form("form#edit-client-form", %{
      "edit_client_form" => %{"pipelines_may_act_as" => "true"}
    })
    |> render_submit()

    assert reload_user(user, tenant).pipelines_may_act_as == true
  end

  test "a test admin is not offered the box", %{tenant: tenant} do
    test_admin = create_user(%{})
    create_membership(test_admin, tenant, "test_admin")
    user = create_client(tenant, %{pipelines_may_act_as: true})

    {:ok, view, _html} =
      live_isolated(build_conn(), HostLive, session: %{"tenant" => tenant, "user" => test_admin})

    open_create_modal(view)
    refute has_element?(view, "#create_client_pipelines_may_act_as")

    open_edit_modal(view, user)
    refute has_element?(view, "#edit_client_pipelines_may_act_as")

    # A save from that modal leaves the grant alone.
    view
    |> form("form#edit-client-form", %{
      "edit_client_form" => %{"display_name" => "Renamed by a test admin"}
    })
    |> render_submit()

    reloaded = reload_user(user, tenant)
    assert reloaded.display_name == "Renamed by a test admin"
    assert reloaded.pipelines_may_act_as == true
  end
end
