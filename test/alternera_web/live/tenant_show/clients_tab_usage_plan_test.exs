defmodule AlterneraWeb.TenantShow.ClientsTabUsagePlanTest do
  @moduledoc """
  The Usage plan select of the create and edit client modals
  (`Client.usage_plan_id`).

  The tab loads its rows via Task + send_update, so row assertions poll with
  `assert_eventually/1`.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  require Ash.Query

  alias Alternera.Accounts.{Client, UsagePlan}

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

  defp open_tab(conn, tenant) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=clients")
    view
  end

  defp tenant_clients(tenant) do
    Client
    |> Ash.Query.filter(tenant_id == ^tenant.id)
    |> Ash.read!(authorize?: false, tenant: tenant.id)
  end

  defp reload_user(user, tenant),
    do: Ash.get!(Client, user.id, tenant: tenant.id, authorize?: false)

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

  describe "the select" do
    test "create stores the picked plan", %{conn: conn, tenant: tenant, plan: plan} do
      view = open_tab(conn, tenant)
      view |> element("#new-client") |> render_click()

      assert has_element?(view, "#create_client_usage_plan option", "No plan")
      assert has_element?(view, "#create_client_usage_plan option[value='#{plan.id}']")

      view
      |> form("form#create-client-form", %{
        "create_client_form" => %{"display_name" => "Partner app", "usage_plan_id" => plan.id}
      })
      |> render_submit()

      assert [user] = tenant_clients(tenant)
      assert user.usage_plan_id == plan.id
    end

    test "an edit shows the stored plan and clears it with No plan", %{
      conn: conn,
      tenant: tenant,
      plan: plan
    } do
      user = create_client(tenant, %{usage_plan_id: plan.id})
      view = open_tab(conn, tenant)
      open_edit_modal(view, user)

      assert has_element?(
               view,
               "#edit_client_usage_plan option[value='#{plan.id}'][selected]"
             )

      submit_edit(view, %{"usage_plan_id" => ""})

      assert reload_user(user, tenant).usage_plan_id == nil
    end

    test "an edit assigns a plan", %{conn: conn, tenant: tenant, plan: plan} do
      user = create_client(tenant, %{})
      view = open_tab(conn, tenant)
      open_edit_modal(view, user)

      submit_edit(view, %{"usage_plan_id" => plan.id})

      assert reload_user(user, tenant).usage_plan_id == plan.id
    end
  end
end
