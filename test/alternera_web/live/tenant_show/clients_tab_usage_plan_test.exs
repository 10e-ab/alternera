defmodule AlterneraWeb.TenantShow.ClientsTabUsagePlanTest do
  @moduledoc """
  The Usage plan select of the client tab (`Client.usage_plan_id`).
  """

  use AlterneraWeb.ConnCase, async: true

  import AlterneraWeb.WorkbenchHelpers, only: [open_client: 3, save_client: 2]
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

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

  defp reload_user(user, tenant),
    do: Ash.get!(Client, user.id, tenant: tenant.id, authorize?: false)

  describe "the select" do
    test "an edit shows the stored plan and clears it with No plan", %{
      conn: conn,
      tenant: tenant,
      plan: plan
    } do
      user = create_client(tenant, %{usage_plan_id: plan.id})
      view = open_client(conn, tenant, user)

      assert has_element?(view, "#p0-client-usage-plan option[value='']", "No plan")

      assert has_element?(
               view,
               "#p0-client-usage-plan option[value='#{plan.id}'][selected]"
             )

      save_client(view, %{"usage_plan_id" => ""})

      assert reload_user(user, tenant).usage_plan_id == nil
    end

    test "an edit assigns a plan", %{conn: conn, tenant: tenant, plan: plan} do
      user = create_client(tenant, %{})
      view = open_client(conn, tenant, user)

      save_client(view, %{"usage_plan_id" => plan.id})

      assert reload_user(user, tenant).usage_plan_id == plan.id
    end
  end
end
