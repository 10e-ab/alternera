defmodule AlterneraProxyWeb.TenantShow.ProxyUsersTabTestControlTest do
  @moduledoc """
  The "Test-control headers" checkbox of the create and edit proxy-user
  modals, and the badge the list shows for a user that has it.

  The flag is `ProxyUser.test_control_headers`: it lets that user's requests
  create, update and delete the tenant's tests with the
  `ALTERNERA-PROXY-TEST-*` headers. It is off unless ticked, an unticked box
  on edit stores `false`, and no other action of the tab (an unrelated edit,
  activate/deactivate, regenerate) may change it.

  The tab loads its rows via Task + send_update, so row assertions poll with
  `assert_eventually/1`.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  require Ash.Query

  alias AlterneraProxy.Accounts.ProxyUser

  @hint "Lets this user's requests create, update and delete tests with the ALTERNERA-PROXY-TEST-* headers."

  setup %{conn: conn} do
    tenant = create_tenant()

    # create_user(current_tenant_id:) creates a tenant_admin membership.
    admin = create_user(%{current_tenant_id: tenant.id})

    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

  # Mounted by each test AFTER its proxy users exist: the tab reads its rows
  # once, when it mounts.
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

  # The row's edit button arrives with the async load.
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

  describe "create modal" do
    test "offers the box unticked, with its label and hint", %{conn: conn, tenant: tenant} do
      view = open_tab(conn, tenant)
      open_create_modal(view)

      assert has_element?(view, "#create_proxy_user_test_control_headers")
      refute has_element?(view, "#create_proxy_user_test_control_headers[checked]")

      assert has_element?(
               view,
               "label[for='create_proxy_user_test_control_headers']",
               "Test-control headers"
             )

      assert has_element?(view, "#create_proxy_user_test_control_headers_hint", @hint)
    end

    test "a ticked box stores the flag, and the list marks the user", %{
      conn: conn,
      tenant: tenant
    } do
      view = open_tab(conn, tenant)
      open_create_modal(view)

      submit_create(view, %{
        "display_name" => "CI Pipeline",
        "test_control_headers" => "true"
      })

      assert [user] = tenant_proxy_users(tenant)
      assert user.test_control_headers == true

      assert_eventually(fn ->
        assert has_element?(view, "#proxy-user-test-control-#{user.id}", "Test control")
      end)
    end

    test "an unticked box stores false, and the list does not mark the user", %{
      conn: conn,
      tenant: tenant
    } do
      view = open_tab(conn, tenant)
      open_create_modal(view)

      # Submitted as the form stands: the hidden input beside the box sends
      # "false" for it.
      submit_create(view, %{"display_name" => "Mobile App"})

      assert [user] = tenant_proxy_users(tenant)
      assert user.test_control_headers == false

      assert_eventually(fn ->
        assert has_element?(view, "#edit-proxy-user-#{user.id}")
      end)

      refute has_element?(view, "#proxy-user-test-control-#{user.id}")
    end

    test "a failed create keeps the box ticked", %{conn: conn, tenant: tenant} do
      # With :client_auth a user may have no forward method (a reverse-only
      # client), so the refusal this test relies on needs the licence off.
      AlterneraProxy.Licensing.put_test_override(
        :features,
        Map.merge(Application.get_env(:alternera_proxy, :features, %{}), %{client_auth: false})
      )

      view = open_tab(conn, tenant)
      open_create_modal(view)

      submit_create(view, %{
        "display_name" => "No Methods",
        "method_password" => "false",
        "test_control_headers" => "true"
      })

      assert has_element?(view, "#create-proxy-user-error")
      assert has_element?(view, "#create_proxy_user_test_control_headers[checked]")
      assert tenant_proxy_users(tenant) == []
    end
  end

  describe "edit modal" do
    test "shows the stored value", %{conn: conn, tenant: tenant} do
      on = create_proxy_user(tenant, %{test_control_headers: true})
      off = create_proxy_user(tenant, %{})
      view = open_tab(conn, tenant)

      open_edit_modal(view, on)
      assert has_element?(view, "#edit_proxy_user_test_control_headers[checked]")
      assert has_element?(view, "#edit_proxy_user_test_control_headers_hint", @hint)

      open_edit_modal(view, off)
      assert has_element?(view, "#edit_proxy_user_test_control_headers")
      refute has_element?(view, "#edit_proxy_user_test_control_headers[checked]")
    end

    test "unticking the box stores false", %{conn: conn, tenant: tenant} do
      user = create_proxy_user(tenant, %{test_control_headers: true})
      view = open_tab(conn, tenant)

      open_edit_modal(view, user)
      submit_edit(view, %{"test_control_headers" => "false"})

      refute has_element?(view, "form#edit-proxy-user-form")
      assert reload_user(user, tenant).test_control_headers == false

      assert_eventually(fn ->
        assert has_element?(view, "#edit-proxy-user-#{user.id}")
        refute has_element?(view, "#proxy-user-test-control-#{user.id}")
      end)
    end

    test "ticking the box stores true", %{conn: conn, tenant: tenant} do
      user = create_proxy_user(tenant, %{})
      view = open_tab(conn, tenant)

      open_edit_modal(view, user)
      submit_edit(view, %{"test_control_headers" => "true"})

      assert reload_user(user, tenant).test_control_headers == true

      assert_eventually(fn ->
        assert has_element?(view, "#proxy-user-test-control-#{user.id}")
      end)
    end

    test "editing another field keeps the flag on", %{conn: conn, tenant: tenant} do
      user = create_proxy_user(tenant, %{test_control_headers: true})
      view = open_tab(conn, tenant)

      open_edit_modal(view, user)
      # Only the name is changed; the box goes out as the modal rendered it.
      submit_edit(view, %{"display_name" => "Renamed"})

      reloaded = reload_user(user, tenant)
      assert reloaded.display_name == "Renamed"
      assert reloaded.test_control_headers == true
    end
  end

  describe "list" do
    test "marks a user that has the flag and no other", %{conn: conn, tenant: tenant} do
      on = create_proxy_user(tenant, %{test_control_headers: true})
      off = create_proxy_user(tenant, %{})
      view = open_tab(conn, tenant)

      assert_eventually(fn ->
        assert has_element?(view, "#edit-proxy-user-#{off.id}")
        assert has_element?(view, "#proxy-user-test-control-#{on.id}", "Test control")
      end)

      refute has_element?(view, "#proxy-user-test-control-#{off.id}")
    end
  end

  describe "the tab's other actions" do
    test "deactivating, activating and regenerating leave the flag on", %{
      conn: conn,
      tenant: tenant
    } do
      user = create_proxy_user(tenant, %{test_control_headers: true})
      toggle = "button[phx-click='toggle_proxy_user'][phx-value-id='#{user.id}']"
      view = open_tab(conn, tenant)

      assert_eventually(fn -> assert has_element?(view, toggle) end)

      view |> element(toggle) |> render_click()
      assert %{active: false, test_control_headers: true} = reload_user(user, tenant)

      view |> element(toggle) |> render_click()
      assert %{active: true, test_control_headers: true} = reload_user(user, tenant)

      view |> element("#regenerate-proxy-user-#{user.id}") |> render_click()
      assert has_element?(view, "#new-proxy-user-credentials")
      assert reload_user(user, tenant).test_control_headers == true
    end
  end
end
