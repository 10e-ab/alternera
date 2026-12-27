defmodule AlterneraWeb.TenantShow.ReverseSitesTabEnvironmentTest do
  @moduledoc """
  The Environment of a reverse site (`ReverseSite.environment_id`): the
  Environment section of the Workbench's site tab, and the Environment column of the Sites list. Every environment
  needs the `:environments` licence but the tenant's built-in Saved one:
  without it they offer Saved alone, and a save leaves a stored environment
  the licence no longer covers alone.
  """

  use AlterneraWeb.ConnCase, async: true
  import AlterneraWeb.WorkbenchHelpers, only: [open_workbench: 2]
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Licensing
  alias Alternera.Proxy.ReverseSite
  alias Alternera.Testing.Environment
  alias AlterneraWeb.Workbench.ReverseSiteItem
  alias AlterneraWeb.WorkbenchLive

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    staging = create_environment(tenant, "Staging", "#F59E0B")
    production = create_environment(tenant, "Production", "#EF4444")
    site = create_site(tenant, %{name: "Public API"})

    {:ok,
     conn: log_in_user(conn, admin),
     tenant: tenant,
     site: site,
     staging: staging,
     production: production}
  end

  defp put_features(environments?) do
    features = Map.new(Licensing.configured_features())

    Licensing.put_test_override(
      :features,
      features |> Map.put(:environments, environments?) |> Map.put(:reverse_proxy, true)
    )
  end

  defp create_environment(tenant, name, color) do
    Environment
    |> Ash.Changeset.for_create(:create, %{tenant_id: tenant.id, name: name, color: color})
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_site(tenant, attrs) do
    tag = System.unique_integer([:positive])

    defaults = %{
      name: "Env Site #{tag}",
      hostnames: ["env-#{tag}.alternera-test.example"],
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

  defp submit(view, params) do
    view
    |> form("form#p0-reverse-site-form", %{"site_form" => params})
    |> render_change()

    view |> element("form#p0-reverse-site-form") |> render_submit()
  end

  defp stored(tenant, site),
    do: Ash.get!(ReverseSite, site.id, tenant: tenant.id, authorize?: false)

  describe "licensed" do
    setup do
      put_features(true)
      :ok
    end

    test "an edit sets the environment and None clears it", %{
      conn: conn,
      tenant: tenant,
      site: site,
      staging: staging
    } do
      view = open_workbench(conn, "reverse-site:#{tenant.id}:#{site.id}")

      assert has_element?(view, "#p0-reverse-site-environment-select option[value='']", "None")

      assert has_element?(
               view,
               "#p0-reverse-site-environment-select option[value='#{staging.id}']"
             )

      submit(view, %{"environment_id" => staging.id})
      assert stored(tenant, site).environment_id == staging.id

      view = open_workbench(conn, "reverse-site:#{tenant.id}:#{site.id}")

      assert has_element?(
               view,
               "#p0-reverse-site-environment-select option[value='#{staging.id}'][selected]"
             )

      submit(view, %{"environment_id" => ""})
      assert stored(tenant, site).environment_id == nil
    end

    test "the list names the site's environment", %{
      conn: conn,
      tenant: tenant,
      site: site,
      production: production
    } do
      other = create_site(tenant, %{name: "Staging API", environment_id: production.id})
      view = open_tab(conn, tenant)

      assert has_element?(view, "#site-environment-#{other.id}", "Production")
      assert has_element?(view, "#site-environment-#{other.id} [style*='#EF4444']")
      assert has_element?(view, "#site-environment-#{site.id}", "—")
    end
  end

  describe "unlicensed" do
    setup do
      put_features(false)
      :ok
    end

    test "the select offers Saved alone, and a save keeps the stored environment", %{
      conn: conn,
      tenant: tenant,
      staging: staging
    } do
      {:ok, saved} = Environment.saved(tenant.id)
      site = create_site(tenant, %{name: "Kept", environment_id: staging.id})
      view = open_tab(conn, tenant)

      # The list names it, marked, as the select does.
      assert has_element?(
               view,
               "#site-environment-#{site.id}",
               "needs the environments licence"
             )

      view = open_workbench(conn, "reverse-site:#{tenant.id}:#{site.id}")

      assert has_element?(
               view,
               "#p0-reverse-site-environment-select option[value='#{saved.id}']",
               "Saved"
             )

      assert has_element?(
               view,
               "#p0-reverse-site-environment-select option[value='#{staging.id}']",
               "needs the environments licence"
             )

      submit(view, %{"name" => "Renamed"})

      assert %{name: "Renamed", environment_id: environment_id} = stored(tenant, site)
      assert environment_id == staging.id
    end

    test "a site can run in Saved", %{conn: conn, tenant: tenant} do
      {:ok, saved} = Environment.saved(tenant.id)
      site = create_site(tenant, %{name: "Preview"})
      view = open_workbench(conn, "reverse-site:#{tenant.id}:#{site.id}")
      submit(view, %{"environment_id" => saved.id})

      assert %{environment_id: environment_id} = stored(tenant, site)
      assert environment_id == saved.id
      assert conn |> open_tab(tenant) |> has_element?("#site-environment-#{site.id}", "Saved")
    end
  end

  describe "the Workbench's site tab" do
    defp mount_workbench(conn, key) do
      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => "http://localhost/monitor", "stored" => nil})
      render_hook(view, "open", %{"item" => key})
      view
    end

    test "sets the environment", %{
      conn: conn,
      tenant: tenant,
      site: site,
      production: production
    } do
      put_features(true)
      view = mount_workbench(conn, ReverseSiteItem.key(tenant.id, site.id))

      assert has_element?(view, "#p0-reverse-site-nav-environment")

      view
      |> form("#p0-reverse-site-form", %{"site_form" => %{"environment_id" => production.id}})
      |> render_change()

      view |> element("#wb-reverse-site-save") |> render_click()
      assert stored(tenant, site).environment_id == production.id
    end

    test "offers Saved alone without the licence", %{
      conn: conn,
      tenant: tenant,
      site: site
    } do
      put_features(false)
      {:ok, saved} = Environment.saved(tenant.id)
      view = mount_workbench(conn, ReverseSiteItem.key(tenant.id, site.id))

      assert has_element?(view, "#p0-reverse-site-form")

      assert has_element?(
               view,
               "#p0-reverse-site-environment-select option[value='#{saved.id}']",
               "Saved"
             )

      assert has_element?(view, "#p0-reverse-site-nav-environment")
    end
  end
end
