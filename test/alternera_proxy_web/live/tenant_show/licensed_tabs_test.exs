defmodule AlterneraProxyWeb.TenantShow.LicensedTabsTest do
  @moduledoc """
  The reverse proxy entries (Sites, Caller sign-in, Usage plans), Variables
  and Authorization exist only while their licensed feature is on.
  Unlicensed they are hidden whatever rows the tenant still holds, their URL
  id lands on the default entry, and the rows are left untouched for when
  the licence comes back.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Proxy.ReverseSite
  alias AlterneraProxy.Testing.{AuthProfile, Environment, Variable}

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

  defp tab_path(tenant, tab), do: "/tenants/#{tenant.id}?tenants_tab=#{tab}"

  # Scoped to this test process and the LiveView it spawns.
  defp put_feature(feature, enabled) do
    global = Application.get_env(:alternera_proxy, :features, %{})
    Licensing.put_test_override(:features, Map.put(global, feature, enabled))
  end

  defp create_site(tenant) do
    attrs = %{
      name: "Site #{System.unique_integer([:positive])}",
      hostnames: ["site-#{System.unique_integer([:positive])}.alternera-lapsed.example"],
      upstream_scheme: :http,
      upstream_host: "origin.example",
      upstream_port: 8080
    }

    ReverseSite
    |> Ash.Changeset.for_create(:create, attrs, tenant: tenant.id)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_environment(tenant) do
    Environment
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "Environment #{System.unique_integer([:positive])}"
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_variable(tenant) do
    Variable
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      key: "VAR_#{System.unique_integer([:positive])}",
      value: "shown-value",
      is_global: true
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_profile(tenant) do
    attrs = %{
      name: "Profile #{System.unique_integer([:positive])}",
      host_pattern: "host-#{System.unique_integer([:positive])}.example.com",
      grant_type: :static_token,
      static_token: "tok-#{System.unique_integer([:positive])}"
    }

    AuthProfile
    |> Ash.Changeset.for_create(:create, attrs, tenant: tenant.id)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp count(resource, tenant),
    do: resource |> Ash.read!(tenant: tenant.id, authorize?: false) |> length()

  defp assert_hidden(conn, tenant, tab) do
    assert {:error, {:live_redirect, %{to: to}}} = live(conn, tab_path(tenant, tab))
    assert to =~ "tenants_tab=overview"

    {:ok, view, _html} = live(conn, to)
    refute has_element?(view, "#tenant-nav-#{tab}")
    refute has_element?(view, "#tenant-nav-select option[value=#{tab}]")
    assert has_element?(view, "#settings-tab")
  end

  describe "unlicensed with rows left" do
    test "Reverse Sites is hidden and the site is kept", %{conn: conn, tenant: tenant} do
      create_site(tenant)
      put_feature(:reverse_proxy, false)

      for tab <- ~w(reverse_sites caller_sign_in usage_plans),
          do: assert_hidden(conn, tenant, tab)

      assert count(ReverseSite, tenant) == 1
    end

    test "Variables is hidden and the rows are kept", %{conn: conn, tenant: tenant} do
      create_environment(tenant)
      create_variable(tenant)
      put_feature(:variables, false)

      assert_hidden(conn, tenant, "variables")
      assert count(Environment, tenant) == 1
      assert count(Variable, tenant) == 1
    end

    test "Authorization is hidden and the profile is kept", %{conn: conn, tenant: tenant} do
      create_profile(tenant)
      put_feature(:auth_profiles, false)

      assert_hidden(conn, tenant, "authorization")
      assert count(AuthProfile, tenant) == 1
    end
  end

  describe "licensed" do
    test "Reverse Sites shows every control", %{conn: conn, tenant: tenant} do
      site = create_site(tenant)
      put_feature(:reverse_proxy, true)

      {:ok, view, _html} = live(conn, tab_path(tenant, "reverse_sites"))

      assert has_element?(view, "#toggle-reverse-proxy")
      assert has_element?(view, "#new-reverse-site")
      assert has_element?(view, "#toggle-site-#{site.id}")
      assert has_element?(view, "#edit-site-#{site.id}")
      assert has_element?(view, "#delete-site-#{site.id}")
      assert has_element?(view, "#new-server-certificate")
      assert has_element?(view, "#generate-server-certificate")

      {:ok, view, _html} = live(conn, tab_path(tenant, "caller_sign_in"))
      assert has_element?(view, "#trusted-issuers-tab")
      assert has_element?(view, "#token-endpoint-section")
      refute has_element?(view, "#reverse-sites-tab")

      {:ok, view, _html} = live(conn, tab_path(tenant, "usage_plans"))
      assert has_element?(view, "#usage-plans-tab")
      refute has_element?(view, "#trusted-issuers-tab")
    end

    test "Variables shows values and every control", %{conn: conn, tenant: tenant} do
      env = create_environment(tenant)
      var = create_variable(tenant)
      put_feature(:variables, true)

      {:ok, view, _html} = live(conn, tab_path(tenant, "variables"))

      assert has_element?(view, "#global-variables-table", "shown-value")
      assert has_element?(view, "#new-environment")
      assert has_element?(view, "#new-global-variable")
      assert has_element?(view, "#new-env-variable")
      assert has_element?(view, "#edit-environment-#{env.id}")
      assert has_element?(view, "#edit-variable-#{var.id}")
      assert has_element?(view, "#delete-variable-#{var.id}")
    end

    test "Authorization shows every control", %{conn: conn, tenant: tenant} do
      profile = create_profile(tenant)
      put_feature(:auth_profiles, true)

      {:ok, view, _html} = live(conn, tab_path(tenant, "authorization"))

      assert has_element?(view, "#new-auth-profile")
      assert has_element?(view, "#fetch-token-#{profile.id}")
      assert has_element?(view, "#toggle-profile-#{profile.id}")
      assert has_element?(view, "#edit-profile-#{profile.id}")
      assert has_element?(view, "#delete-profile-#{profile.id}")
    end
  end
end
