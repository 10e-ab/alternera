defmodule AlterneraProxyWeb.TenantShow.UsagePlansTabTest do
  @moduledoc """
  The Usage plans section of the Reverse Sites tab
  (`TenantShow.UsagePlansTab`): list, create, edit, delete, and the refusal
  to delete a plan still assigned. Creating one, or an edit that lets
  callers send more, needs the `client_auth` licence; without it New is
  disabled under a notice, and tightening and deleting still work.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.UsagePlan
  alias AlterneraProxy.Licensing

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    set_client_auth(true)
    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

  defp set_client_auth(enabled?) do
    features = Map.new(Licensing.configured_features())

    Licensing.put_test_override(
      :features,
      features |> Map.put(:client_auth, enabled?) |> Map.put(:reverse_proxy, true)
    )
  end

  defp create_plan(tenant, attrs) do
    UsagePlan
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{tenant_id: tenant.id, name: "Plan #{System.unique_integer([:positive])}"},
        attrs
      ),
      tenant: tenant.id
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp open_tab(conn, tenant) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=usage_plans")
    view
  end

  defp submit(view, params) do
    view
    |> form("form#usage-plan-form", %{"plan_form" => params})
    |> render_submit()
  end

  defp stored_plans(tenant), do: Ash.read!(UsagePlan, tenant: tenant.id, authorize?: false)

  defp stored(tenant, plan),
    do: Ash.get!(UsagePlan, plan.id, tenant: tenant.id, authorize?: false)

  describe "with the client_auth licence" do
    test "the list shows a plan's rate and quota", %{conn: conn, tenant: tenant} do
      both =
        create_plan(tenant, %{
          name: "Partner",
          rate_requests: 10,
          rate_per_seconds: 1,
          rate_burst: 20,
          quota_requests: 1_000_000,
          quota_period: :day
        })

      rate_only = create_plan(tenant, %{rate_requests: 5, rate_per_seconds: 60})
      view = open_tab(conn, tenant)

      assert has_element?(view, "#usage-plans-list", "Partner")
      assert has_element?(view, "#usage-plan-rate-#{both.id}", "10 / 1 s, burst 20")
      assert has_element?(view, "#usage-plan-quota-#{both.id}", "1,000,000 / day")
      assert has_element?(view, "#usage-plan-rate-#{rate_only.id}", "5 / 60 s, burst 5")
      assert has_element?(view, "#usage-plan-quota-#{rate_only.id}", "None")
      refute has_element?(view, "#usage-plans-unlicensed")
    end

    test "a new plan is created from the form", %{conn: conn, tenant: tenant} do
      view = open_tab(conn, tenant)
      view |> element("#new-usage-plan") |> render_click()

      submit(view, %{
        "name" => " Partner ",
        "description" => "",
        "rate_requests" => "10",
        "rate_per_seconds" => "1",
        "rate_burst" => "",
        "quota_requests" => "1000",
        "quota_period" => "month"
      })

      refute has_element?(view, "form#usage-plan-form")

      assert [
               %{
                 name: "Partner",
                 description: nil,
                 rate_requests: 10,
                 rate_per_seconds: 1,
                 rate_burst: 10,
                 quota_requests: 1000,
                 quota_period: :month
               }
             ] = stored_plans(tenant)

      assert has_element?(view, "#usage-plans-list", "Partner")
    end

    test "a plan without a rate or a quota is refused with the resource's message", %{
      conn: conn,
      tenant: tenant
    } do
      view = open_tab(conn, tenant)
      view |> element("#new-usage-plan") |> render_click()

      submit(view, %{"name" => "Empty", "rate_requests" => "", "quota_requests" => ""})

      assert has_element?(view, "#usage-plan-form-error", "a rate, a quota or both")
      assert stored_plans(tenant) == []
    end

    test "an edit changes the limits and can drop the rate", %{conn: conn, tenant: tenant} do
      plan =
        create_plan(tenant, %{
          rate_requests: 10,
          rate_per_seconds: 1,
          quota_requests: 500,
          quota_period: :day
        })

      view = open_tab(conn, tenant)
      view |> element("#edit-usage-plan-#{plan.id}") |> render_click()

      assert has_element?(view, "#usage-plan-rate-requests[value='10']")
      assert has_element?(view, "#usage-plan-quota-requests[value='500']")

      submit(view, %{"rate_requests" => "", "quota_requests" => "800"})

      refute has_element?(view, "form#usage-plan-form")

      assert %{rate_requests: nil, rate_per_seconds: nil, rate_burst: nil, quota_requests: 800} =
               stored(tenant, plan)
    end

    test "a plan is deleted after a confirm", %{conn: conn, tenant: tenant} do
      plan = create_plan(tenant, %{quota_requests: 100, quota_period: :day})
      view = open_tab(conn, tenant)

      assert has_element?(view, "#delete-usage-plan-#{plan.id}[data-confirm]")
      view |> element("#delete-usage-plan-#{plan.id}") |> render_click()

      refute has_element?(view, "#edit-usage-plan-#{plan.id}")
      assert stored_plans(tenant) == []
    end

    test "a plan still assigned is not deleted, and the error says where", %{
      conn: conn,
      tenant: tenant
    } do
      plan = create_plan(tenant, %{quota_requests: 100, quota_period: :day})
      create_proxy_user(tenant, %{usage_plan_id: plan.id})
      view = open_tab(conn, tenant)

      view |> element("#delete-usage-plan-#{plan.id}") |> render_click()

      assert has_element?(view, "#usage-plans-error", "still assigned to 1 proxy user")
      assert has_element?(view, "#edit-usage-plan-#{plan.id}")
      assert [_plan] = stored_plans(tenant)
    end

    test "a new plan shows in the site and issuer forms", %{conn: conn, tenant: tenant} do
      view = open_tab(conn, tenant)
      view |> element("#new-usage-plan") |> render_click()
      submit(view, %{"name" => "Fresh", "quota_requests" => "100", "quota_period" => "day"})

      [plan] = stored_plans(tenant)

      view |> element("#tenant-nav-caller_sign_in") |> render_click()
      view |> element("#new-trusted-issuer") |> render_click()
      assert has_element?(view, "#trusted-issuer-unmapped-usage-plan option[value='#{plan.id}']")

      view |> element("#tenant-nav-reverse_sites") |> render_click()
      view |> element("#new-reverse-site") |> render_click()
      view |> element("#reverse-site-sign-in-required") |> render_click()
      assert has_element?(view, "#reverse-site-default-usage-plan option[value='#{plan.id}']")
    end
  end

  describe "without the client_auth licence" do
    setup do
      set_client_auth(false)
      :ok
    end

    test "the list shows, New is disabled under a notice", %{conn: conn, tenant: tenant} do
      plan = create_plan(tenant, %{quota_requests: 100, quota_period: :day})
      view = open_tab(conn, tenant)

      assert has_element?(view, "#usage-plans-unlicensed", "client auth licence")
      assert has_element?(view, "#new-usage-plan[disabled]")
      assert has_element?(view, "#usage-plan-quota-#{plan.id}", "100 / day")
    end

    test "an edit may tighten a plan but not loosen it", %{conn: conn, tenant: tenant} do
      plan = create_plan(tenant, %{quota_requests: 100, quota_period: :day})
      view = open_tab(conn, tenant)
      view |> element("#edit-usage-plan-#{plan.id}") |> render_click()

      assert has_element?(view, "#usage-plan-form-unlicensed")

      submit(view, %{"quota_requests" => "500"})
      assert has_element?(view, "#usage-plan-form-error", "needs the client auth licence")
      assert stored(tenant, plan).quota_requests == 100

      submit(view, %{"name" => "Tighter", "quota_requests" => "50"})
      refute has_element?(view, "form#usage-plan-form")
      assert %{name: "Tighter", quota_requests: 50} = stored(tenant, plan)
    end

    test "deleting still works", %{conn: conn, tenant: tenant} do
      plan = create_plan(tenant, %{quota_requests: 100, quota_period: :day})
      view = open_tab(conn, tenant)

      view |> element("#delete-usage-plan-#{plan.id}") |> render_click()
      assert stored_plans(tenant) == []
    end
  end
end
