defmodule AlterneraWeb.TenantShow.LicensedTabsTest do
  @moduledoc """
  The reverse proxy entries (Sites, Caller sign-in, Usage plans), Variables
  and Authorization show every control to a tenant admin. Environments
  exists only while its licensed feature is on: unlicensed it is hidden
  whatever rows the tenant still holds, its URL id lands on the default
  entry, and the rows are left untouched for when the licence comes back.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Licensing
  alias Alternera.Proxy.ReverseSite
  alias Alternera.Testing.{AuthProfile, Environment, Variable}

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

  defp tab_path(tenant, tab), do: "/tenants/#{tenant.id}?tenants_tab=#{tab}"

  # Scoped to this test process and the LiveView it spawns.
  defp put_feature(feature, enabled) do
    global = Application.get_env(:alternera, :features, %{})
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

  describe "unlicensed with rows left" do
    test "Environments is hidden and the environment is kept", %{conn: conn, tenant: tenant} do
      create_environment(tenant)
      put_feature(:environments, false)

      assert {:error, {:live_redirect, %{to: to}}} =
               live(conn, tab_path(tenant, "environments"))

      assert to =~ "tenants_tab=overview"

      {:ok, view, _html} = live(conn, to)
      refute has_element?(view, "#tenant-nav-environments")
      refute has_element?(view, "#tenant-nav-select option[value=environments]")
      assert has_element?(view, "#settings-tab")
      # The created one, beside the built-in Saved.
      assert count(Environment, tenant) == 2
    end
  end

  describe "with every control" do
    test "Reverse Sites shows every control", %{conn: conn, tenant: tenant} do
      site = create_site(tenant)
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

      {:ok, view, _html} = live(conn, tab_path(tenant, "variables"))

      assert has_element?(view, "#variables-table", "shown-value")
      assert has_element?(view, "#new-global-variable")
      assert has_element?(view, "#variables-column-#{env.id}")
      assert has_element?(view, "#new-variable-#{var.key}-#{env.id}")
      assert has_element?(view, "#edit-variable-#{var.id}")
      assert has_element?(view, "#delete-variable-#{var.id}")
      # The environments themselves are on their own page.
      refute has_element?(view, "#new-environment")
    end

    test "Environments shows every control", %{conn: conn, tenant: tenant} do
      env = create_environment(tenant)
      put_feature(:environments, true)

      {:ok, view, _html} = live(conn, tab_path(tenant, "environments"))

      assert has_element?(view, "#new-environment")
      assert has_element?(view, "#edit-environment-#{env.id}")
      assert has_element?(view, "#delete-environment-#{env.id}")
      assert has_element?(view, "#move-environment-up-#{env.id}")
      assert has_element?(view, "#move-environment-down-#{env.id}")
    end

    test "Authorization shows every control", %{conn: conn, tenant: tenant} do
      profile = create_profile(tenant)

      {:ok, view, _html} = live(conn, tab_path(tenant, "authorization"))

      assert has_element?(view, "#new-auth-profile")
      assert has_element?(view, "#fetch-token-#{profile.id}")
      assert has_element?(view, "#toggle-profile-#{profile.id}")
      assert has_element?(view, "#edit-profile-#{profile.id}")
      assert has_element?(view, "#delete-profile-#{profile.id}")
    end
  end
end
