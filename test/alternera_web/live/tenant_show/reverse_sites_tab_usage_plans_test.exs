defmodule AlterneraWeb.TenantShow.ReverseSitesTabUsagePlansTest do
  @moduledoc """
  The usage plan fields of the reverse site form, under Sign-in: the plan
  for signed-in clients (`default_usage_plan_id`), the plan for anonymous
  clients (`anonymous_usage_plan_id`, shown only while sign-in is optional
  and cleared by a save in any other mode) and the Send RateLimit fields
  switch (`rate_limit_fields`).
  """

  use AlterneraWeb.ConnCase, async: true
  import AlterneraWeb.WorkbenchHelpers, only: [open_workbench: 2]
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Accounts.UsagePlan
  alias Alternera.Proxy.ReverseSite

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    plan = create_plan(tenant, "Partner")
    other = create_plan(tenant, "Anonymous")
    {:ok, conn: log_in_user(conn, admin), tenant: tenant, plan: plan, other: other}
  end

  defp create_plan(tenant, name) do
    UsagePlan
    |> Ash.Changeset.for_create(
      :create,
      %{tenant_id: tenant.id, name: name, rate_requests: 10, rate_per_seconds: 1},
      tenant: tenant.id
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_site(tenant, attrs) do
    tag = System.unique_integer([:positive])

    defaults = %{
      name: "Plan Site #{tag}",
      hostnames: ["plan-#{tag}.alternera-test.example"],
      upstream_scheme: :http,
      upstream_host: "origin.example",
      upstream_port: 8080
    }

    ReverseSite
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs), tenant: tenant.id)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp open_edit_form(conn, tenant, site) do
    open_workbench(conn, "reverse-site:#{tenant.id}:#{site.id}")
  end

  defp pick_mode(view, mode),
    do: view |> element("#p0-reverse-site-sign-in-#{mode}") |> render_click()

  defp submit(view, params) do
    view
    |> form("form#p0-reverse-site-form", %{"site_form" => params})
    |> render_change()

    view |> element("form#p0-reverse-site-form") |> render_submit()
  end

  defp stored(tenant, site),
    do: Ash.get!(ReverseSite, site.id, tenant: tenant.id, authorize?: false)

  describe "usage plan fields" do
    test "an open site shows no plan fields", %{conn: conn, tenant: tenant} do
      view = open_workbench(conn, "reverse-site:#{tenant.id}:new")

      refute has_element?(view, "#p0-reverse-site-default-usage-plan")
      refute has_element?(view, "#p0-reverse-site-anonymous-usage-plan")
      refute has_element?(view, "#p0-reverse-site-rate-limit-fields")
    end

    test "the anonymous plan shows only while sign-in is optional", %{
      conn: conn,
      tenant: tenant
    } do
      view = open_workbench(conn, "reverse-site:#{tenant.id}:new")

      pick_mode(view, :required)
      assert has_element?(view, "#p0-reverse-site-default-usage-plan")
      refute has_element?(view, "#p0-reverse-site-anonymous-usage-plan")
      assert has_element?(view, "#p0-reverse-site-rate-limit-fields")

      pick_mode(view, :optional)
      assert has_element?(view, "#p0-reverse-site-anonymous-usage-plan option", "No plan")
    end

    test "a new optional site saves both plans and the switch", %{
      conn: conn,
      tenant: tenant,
      plan: plan,
      other: other
    } do
      view = open_workbench(conn, "reverse-site:#{tenant.id}:new")
      pick_mode(view, :optional)

      tag = System.unique_integer([:positive])

      submit(view, %{
        "name" => "Planned #{tag}",
        "hostnames" => "planned-#{tag}.alternera-test.example",
        "upstream_scheme" => "http",
        "upstream_host" => "upstream.internal",
        "upstream_port" => "8080",
        "default_usage_plan_id" => plan.id,
        "anonymous_usage_plan_id" => other.id,
        "rate_limit_fields" => "true"
      })

      refute has_element?(view, "#p0-reverse-site-error")

      plan_id = plan.id
      other_id = other.id

      assert [
               %{
                 sign_in: :optional,
                 default_usage_plan_id: ^plan_id,
                 anonymous_usage_plan_id: ^other_id,
                 rate_limit_fields: true
               }
             ] = Ash.read!(ReverseSite, tenant: tenant.id, authorize?: false)
    end

    test "an edit shows the stored plans and clears them with No plan", %{
      conn: conn,
      tenant: tenant,
      plan: plan,
      other: other
    } do
      site =
        create_site(tenant, %{
          sign_in: :optional,
          default_usage_plan_id: plan.id,
          anonymous_usage_plan_id: other.id,
          rate_limit_fields: true
        })

      view = open_edit_form(conn, tenant, site)

      assert has_element?(
               view,
               "#p0-reverse-site-default-usage-plan option[value='#{plan.id}'][selected]"
             )

      assert has_element?(
               view,
               "#p0-reverse-site-anonymous-usage-plan option[value='#{other.id}'][selected]"
             )

      assert has_element?(view, "#p0-reverse-site-rate-limit-fields[checked]")

      submit(view, %{
        "default_usage_plan_id" => "",
        "anonymous_usage_plan_id" => "",
        "rate_limit_fields" => "false"
      })

      refute has_element?(view, "#p0-reverse-site-error")

      assert %{default_usage_plan_id: nil, anonymous_usage_plan_id: nil, rate_limit_fields: false} =
               stored(tenant, site)
    end

    test "moving sign-in off optional clears the anonymous plan in the same save", %{
      conn: conn,
      tenant: tenant,
      plan: plan,
      other: other
    } do
      site =
        create_site(tenant, %{
          sign_in: :optional,
          default_usage_plan_id: plan.id,
          anonymous_usage_plan_id: other.id
        })

      view = open_edit_form(conn, tenant, site)
      pick_mode(view, :required)

      refute has_element?(view, "#p0-reverse-site-anonymous-usage-plan")
      submit(view, %{})

      refute has_element?(view, "#p0-reverse-site-error")
      plan_id = plan.id

      assert %{sign_in: :required, default_usage_plan_id: ^plan_id, anonymous_usage_plan_id: nil} =
               stored(tenant, site)
    end

    test "moving sign-in to open keeps the plan for signed-in clients", %{
      conn: conn,
      tenant: tenant,
      plan: plan,
      other: other
    } do
      site =
        create_site(tenant, %{
          sign_in: :optional,
          default_usage_plan_id: plan.id,
          anonymous_usage_plan_id: other.id
        })

      view = open_edit_form(conn, tenant, site)
      pick_mode(view, :open)
      submit(view, %{})

      plan_id = plan.id

      assert %{sign_in: :open, default_usage_plan_id: ^plan_id, anonymous_usage_plan_id: nil} =
               stored(tenant, site)
    end
  end
end
