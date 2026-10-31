defmodule AlterneraProxyWeb.ReverseSitesTabConnectionCapRowTest do
  @moduledoc """
  A reverse site's connection cap (`max_concurrent_connections`) is visible
  in the site list: a site with a cap carries a secondary line under its
  hostnames, a site without one shows nothing extra.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.ReverseSite

  setup %{conn: conn} do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    admin =
      create_user(%{
        email: "reverse-site-cap-row-admin-#{unique_id}@test.com",
        name: "Reverse Site Cap Row Admin #{unique_id}",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

  defp open_tab(conn, tenant) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=reverse_sites")
    view
  end

  defp create_site(tenant, attrs) do
    tag = System.unique_integer([:positive])

    defaults = %{
      name: "Listed Site #{tag}",
      hostnames: ["listed-#{tag}.alternera-test.example"],
      upstream_scheme: :http,
      upstream_host: "origin.example",
      upstream_port: 8080
    }

    ReverseSite
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs), tenant: tenant.id)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  test "a site with a cap shows it on its row, a site without one does not", %{
    conn: conn,
    tenant: tenant
  } do
    capped = create_site(tenant, %{max_concurrent_connections: 50})
    uncapped = create_site(tenant, %{})

    view = open_tab(conn, tenant)

    assert has_element?(
             view,
             "#reverse-sites-list #site-max-connections-#{capped.id}",
             "max 50 connections"
           )

    # Both rows are listed; only the capped one carries the line.
    assert has_element?(view, "#toggle-site-#{uncapped.id}")
    refute has_element?(view, "#site-max-connections-#{uncapped.id}")
  end

  test "a list of sites without a cap has no cap text at all", %{conn: conn, tenant: tenant} do
    site = create_site(tenant, %{})

    view = open_tab(conn, tenant)

    assert has_element?(view, "#toggle-site-#{site.id}")
    refute has_element?(view, "#reverse-sites-list [id^='site-max-connections-']")
    refute has_element?(view, "#resizable-table-reverse-sites-list", "connection")
  end

  test "a cap of one reads in the singular", %{conn: conn, tenant: tenant} do
    site = create_site(tenant, %{max_concurrent_connections: 1})

    view = open_tab(conn, tenant)

    assert has_element?(view, "#site-max-connections-#{site.id}", "max 1 connection")
    refute has_element?(view, "#site-max-connections-#{site.id}", "connections")
  end
end
