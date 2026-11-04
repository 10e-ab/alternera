defmodule AlterneraProxyWeb.TenantShow.ReverseSitesTabUsagePlansTest do
  @moduledoc """
  The usage plan fields of the reverse site form, under Sign-in: the plan
  for signed-in callers (`default_usage_plan_id`), the plan for anonymous
  callers (`anonymous_usage_plan_id`, shown only while sign-in is optional
  and cleared by a save in any other mode) and the Send RateLimit fields
  switch (`rate_limit_fields`). All need the `client_auth` licence; without
  it they are gone, and a stored plan shows read-only.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.UsagePlan
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Proxy.ReverseSite

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    set_client_auth(true)
    plan = create_plan(tenant, "Partner")
    other = create_plan(tenant, "Anonymous")
    {:ok, conn: log_in_user(conn, admin), tenant: tenant, plan: plan, other: other}
  end

  defp set_client_auth(enabled?) do
    features = Map.new(Licensing.configured_features())

    Licensing.put_test_override(
      :features,
      features |> Map.put(:client_auth, enabled?) |> Map.put(:reverse_proxy, true)
    )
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

  defp open_tab(conn, tenant) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=reverse_sites")
    view
  end

  defp open_edit_form(conn, tenant, site) do
    view = open_tab(conn, tenant)
    view |> element("#edit-site-#{site.id}") |> render_click()
    view
  end

  defp pick_mode(view, mode),
    do: view |> element("#reverse-site-sign-in-#{mode}") |> render_click()

  defp submit(view, params) do
    view
    |> form("form#reverse-site-form", %{"site_form" => params})
    |> render_submit()
  end

  defp stored(tenant, site),
    do: Ash.get!(ReverseSite, site.id, tenant: tenant.id, authorize?: false)

  describe "with the client_auth licence" do
    test "an open site shows no plan fields", %{conn: conn, tenant: tenant} do
      view = open_tab(conn, tenant)
      view |> element("#new-reverse-site") |> render_click()

      refute has_element?(view, "#reverse-site-default-usage-plan")
      refute has_element?(view, "#reverse-site-anonymous-usage-plan")
      refute has_element?(view, "#reverse-site-rate-limit-fields")
    end

    test "the anonymous plan shows only while sign-in is optional", %{
      conn: conn,
      tenant: tenant
    } do
      view = open_tab(conn, tenant)
      view |> element("#new-reverse-site") |> render_click()

      pick_mode(view, :required)
      assert has_element?(view, "#reverse-site-default-usage-plan")
      refute has_element?(view, "#reverse-site-anonymous-usage-plan")
      assert has_element?(view, "#reverse-site-rate-limit-fields")

      pick_mode(view, :optional)
      assert has_element?(view, "#reverse-site-anonymous-usage-plan option", "No plan")
    end

    test "a new optional site saves both plans and the switch", %{
      conn: conn,
      tenant: tenant,
      plan: plan,
      other: other
    } do
      view = open_tab(conn, tenant)
      view |> element("#new-reverse-site") |> render_click()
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

      refute has_element?(view, "form#reverse-site-form")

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
               "#reverse-site-default-usage-plan option[value='#{plan.id}'][selected]"
             )

      assert has_element?(
               view,
               "#reverse-site-anonymous-usage-plan option[value='#{other.id}'][selected]"
             )

      assert has_element?(view, "#reverse-site-rate-limit-fields[checked]")

      submit(view, %{
        "default_usage_plan_id" => "",
        "anonymous_usage_plan_id" => "",
        "rate_limit_fields" => "false"
      })

      refute has_element?(view, "form#reverse-site-form")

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

      refute has_element?(view, "#reverse-site-anonymous-usage-plan")
      submit(view, %{})

      refute has_element?(view, "form#reverse-site-form")
      plan_id = plan.id

      assert %{sign_in: :required, default_usage_plan_id: ^plan_id, anonymous_usage_plan_id: nil} =
               stored(tenant, site)
    end

    test "moving sign-in to open keeps the plan for signed-in callers", %{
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

  describe "without the client_auth licence" do
    setup do
      set_client_auth(false)
      :ok
    end

    test "the plan fields are gone, a stored plan shows read-only and an edit keeps it", %{
      conn: conn,
      tenant: tenant,
      plan: plan
    } do
      site = create_site(tenant, %{sign_in: :required, default_usage_plan_id: plan.id})
      view = open_edit_form(conn, tenant, site)

      refute has_element?(view, "#reverse-site-default-usage-plan")
      refute has_element?(view, "#reverse-site-rate-limit-fields")

      assert has_element?(view, "#reverse-site-sign-in-unlicensed-default-plan", "Partner")

      submit(view, %{"name" => "Renamed"})

      refute has_element?(view, "form#reverse-site-form")
      plan_id = plan.id
      assert %{name: "Renamed", default_usage_plan_id: ^plan_id} = stored(tenant, site)
    end
  end
end
