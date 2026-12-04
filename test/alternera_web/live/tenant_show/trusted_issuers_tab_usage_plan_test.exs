defmodule AlterneraWeb.TenantShow.TrustedIssuersTabUsagePlanTest do
  @moduledoc """
  The Plan for unmapped callers select of the trusted issuer form
  (`TrustedIssuer.unmapped_usage_plan_id`).
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Accounts.{TrustedIssuer, UsagePlan}

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})

    plan =
      UsagePlan
      |> Ash.Changeset.for_create(
        :create,
        %{tenant_id: tenant.id, name: "Partner", quota_requests: 1000, quota_period: :day},
        tenant: tenant.id
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, conn: log_in_user(conn, admin), tenant: tenant, plan: plan}
  end

  defp create_issuer(tenant, attrs) do
    tag = System.unique_integer([:positive])

    TrustedIssuer
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Issuer #{tag}",
          issuer: "https://login-#{tag}.example.com/",
          jwks_url: "https://login-#{tag}.example.com/jwks.json",
          audiences: ["orders-api"],
          accept_unmapped_subjects: true
        },
        attrs
      ),
      tenant: tenant.id
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp open_edit(conn, tenant, issuer) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=caller_sign_in")
    view |> element("#edit-trusted-issuer-#{issuer.id}") |> render_click()
    view
  end

  defp submit(view, params) do
    view
    |> form("form#trusted-issuer-form", %{"issuer_form" => params})
    |> render_submit()
  end

  defp stored(tenant, issuer),
    do: Ash.get!(TrustedIssuer, issuer.id, tenant: tenant.id, authorize?: false)

  test "a plan is assigned, shown in the list, and cleared with No plan", %{
    conn: conn,
    tenant: tenant,
    plan: plan
  } do
    issuer = create_issuer(tenant, %{})
    view = open_edit(conn, tenant, issuer)

    assert has_element?(view, "#trusted-issuer-unmapped-usage-plan option", "No plan")
    submit(view, %{"unmapped_usage_plan_id" => plan.id})

    refute has_element?(view, "form#trusted-issuer-form")
    assert stored(tenant, issuer).unmapped_usage_plan_id == plan.id
    assert has_element?(view, "#trusted-issuer-unmapped-#{issuer.id}", "plan Partner")

    view |> element("#edit-trusted-issuer-#{issuer.id}") |> render_click()

    assert has_element?(
             view,
             "#trusted-issuer-unmapped-usage-plan option[value='#{plan.id}'][selected]"
           )

    submit(view, %{"unmapped_usage_plan_id" => ""})
    assert stored(tenant, issuer).unmapped_usage_plan_id == nil
  end
end
