defmodule AlterneraProxyWeb.TenantShow.ProxyUsersTabUsagePlanTest do
  @moduledoc """
  The Usage plan select of the create and edit proxy-user modals
  (`ProxyUser.usage_plan_id`). Like Groups it needs the `:client_auth`
  licence: without it the select is not rendered and a save leaves the
  stored plan alone.

  The tab loads its rows via Task + send_update, so row assertions poll with
  `assert_eventually/1`.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  require Ash.Query

  alias AlterneraProxy.Accounts.{ProxyUser, UsagePlan}
  alias AlterneraProxy.Licensing

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})

    plan =
      UsagePlan
      |> Ash.Changeset.for_create(
        :create,
        %{tenant_id: tenant.id, name: "Partner", rate_requests: 10, rate_per_seconds: 1},
        tenant: tenant.id
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, conn: log_in_user(conn, admin), tenant: tenant, plan: plan}
  end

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

  defp reload_user(user, tenant),
    do: Ash.get!(ProxyUser, user.id, tenant: tenant.id, authorize?: false)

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

    test "create stores the picked plan", %{conn: conn, tenant: tenant, plan: plan} do
      view = open_tab(conn, tenant)
      view |> element("#new-proxy-user") |> render_click()

      assert has_element?(view, "#create_proxy_user_usage_plan option", "No plan")
      assert has_element?(view, "#create_proxy_user_usage_plan option[value='#{plan.id}']")

      view
      |> form("form#create-proxy-user-form", %{
        "create_proxy_user_form" => %{"display_name" => "Partner app", "usage_plan_id" => plan.id}
      })
      |> render_submit()

      assert [user] = tenant_proxy_users(tenant)
      assert user.usage_plan_id == plan.id
    end

    test "an edit shows the stored plan and clears it with No plan", %{
      conn: conn,
      tenant: tenant,
      plan: plan
    } do
      user = create_proxy_user(tenant, %{usage_plan_id: plan.id})
      view = open_tab(conn, tenant)
      open_edit_modal(view, user)

      assert has_element?(
               view,
               "#edit_proxy_user_usage_plan option[value='#{plan.id}'][selected]"
             )

      submit_edit(view, %{"usage_plan_id" => ""})

      assert reload_user(user, tenant).usage_plan_id == nil
    end

    test "an edit assigns a plan", %{conn: conn, tenant: tenant, plan: plan} do
      user = create_proxy_user(tenant, %{})
      view = open_tab(conn, tenant)
      open_edit_modal(view, user)

      submit_edit(view, %{"usage_plan_id" => plan.id})

      assert reload_user(user, tenant).usage_plan_id == plan.id
    end
  end

  describe "unlicensed" do
    setup do
      license_client_auth(false)
      :ok
    end

    test "the select is not rendered and an edit keeps the stored plan", %{
      conn: conn,
      tenant: tenant,
      plan: plan
    } do
      user = create_proxy_user(tenant, %{usage_plan_id: plan.id})
      view = open_tab(conn, tenant)
      open_edit_modal(view, user)

      refute has_element?(view, "#edit_proxy_user_usage_plan")
      submit_edit(view, %{"display_name" => "Renamed"})

      assert %{display_name: "Renamed", usage_plan_id: plan_id} = reload_user(user, tenant)
      assert plan_id == plan.id
    end
  end
end
