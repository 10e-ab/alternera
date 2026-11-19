defmodule AlterneraProxyWeb.ReverseSitesTabUpstreamPoolSizeTest do
  @moduledoc """
  The **Upstream connections** input of the reverse site form
  (`upstream_pool_size`): optional, the default size as its placeholder, a
  stored size shows when editing and emptying the box goes back to the
  default, and a value outside 1 to 1024 is named in the form.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.ReverseSite
  alias AlterneraProxy.Settings.Defaults

  @input "#reverse-site-form input#reverse-site-upstream-pool-size"

  setup %{conn: conn} do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    admin =
      create_user(%{
        email: "reverse-site-pool-admin-#{unique_id}@test.com",
        name: "Reverse Site Pool Admin #{unique_id}",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

  defp open_tab(conn, tenant) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=reverse_sites")
    view
  end

  defp open_new_site_form(conn, tenant) do
    view = open_tab(conn, tenant)
    view |> element("#new-reverse-site") |> render_click()
    view
  end

  defp open_edit_form(conn, tenant, site) do
    view = open_tab(conn, tenant)
    view |> element("#edit-site-#{site.id}") |> render_click()
    view
  end

  defp create_site(tenant, attrs) do
    tag = System.unique_integer([:positive])

    defaults = %{
      name: "Pooled Site #{tag}",
      hostnames: ["pooled-#{tag}.alternera-test.example"],
      upstream_scheme: :http,
      upstream_host: "origin.example",
      upstream_port: 8080
    }

    ReverseSite
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs), tenant: tenant.id)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp new_site_params(overrides) do
    tag = System.unique_integer([:positive])

    Map.merge(
      %{
        "name" => "Form Site #{tag}",
        "hostnames" => "form-#{tag}.alternera-test.example",
        "upstream_scheme" => "http",
        "upstream_host" => "upstream.internal",
        "upstream_port" => "8080"
      },
      overrides
    )
  end

  # `form/3` refuses a field the rendered form does not have, so every submit
  # below also proves the input exists under this name.
  defp submit(view, params) do
    view
    |> form("form#reverse-site-form", %{"site_form" => params})
    |> render_submit()
  end

  defp stored_sites(tenant), do: Ash.read!(ReverseSite, tenant: tenant.id, authorize?: false)

  defp stored(tenant, site),
    do: Ash.get!(ReverseSite, site.id, tenant: tenant.id, authorize?: false)

  test "the new-site form has an empty number input with the default as placeholder", %{
    conn: conn,
    tenant: tenant
  } do
    view = open_new_site_form(conn, tenant)
    default = Defaults.reverse_site_upstream_pool_size()

    assert has_element?(
             view,
             @input <>
               "[type='number'][name='site_form[upstream_pool_size]'][min='1'][max='1024']" <>
               "[placeholder='#{default}']"
           )

    refute has_element?(view, @input <> "[value]:not([value=''])")
    assert has_element?(view, "#reverse-site-form label[for='reverse-site-upstream-pool-size']")
  end

  test "a site created with a size stores it; an empty box stores none", %{
    conn: conn,
    tenant: tenant
  } do
    view = open_new_site_form(conn, tenant)
    submit(view, new_site_params(%{"upstream_pool_size" => "128"}))
    refute has_element?(view, "form#reverse-site-form")

    view = open_new_site_form(conn, tenant)
    submit(view, new_site_params(%{"upstream_pool_size" => ""}))
    refute has_element?(view, "form#reverse-site-form")

    assert tenant |> stored_sites() |> Enum.map(& &1.upstream_pool_size) |> Enum.sort() ==
             Enum.sort([128, nil])
  end

  test "editing shows the stored size, changes it, and emptying the box clears it", %{
    conn: conn,
    tenant: tenant
  } do
    site = create_site(tenant, %{upstream_pool_size: 40})

    view = open_edit_form(conn, tenant, site)
    assert has_element?(view, @input <> "[value='40']")
    submit(view, %{"upstream_pool_size" => "96"})
    assert stored(tenant, site).upstream_pool_size == 96

    view = open_edit_form(conn, tenant, site)
    submit(view, %{"upstream_pool_size" => ""})
    assert stored(tenant, site).upstream_pool_size == nil
  end

  test "the HTTP/2 connections box stores a limit, and emptying it goes back to the tenant's",
       %{conn: conn, tenant: tenant} do
    view = open_new_site_form(conn, tenant)

    assert has_element?(
             view,
             "#reverse-site-form input#reverse-site-upstream-http2-connections" <>
               "[type='number'][name='site_form[upstream_http2_connections]'][min='1'][max='50']"
           )

    submit(view, new_site_params(%{"upstream_http2_connections" => "6"}))
    assert [%{upstream_http2_connections: 6} = site] = stored_sites(tenant)

    view = open_edit_form(conn, tenant, site)

    assert has_element?(
             view,
             "#reverse-site-form input#reverse-site-upstream-http2-connections[value='6']"
           )

    submit(view, %{"upstream_http2_connections" => ""})
    assert stored(tenant, site).upstream_http2_connections == nil
  end

  test "a size above 1024 is refused: the form names the field and nothing is created", %{
    conn: conn,
    tenant: tenant
  } do
    view = open_new_site_form(conn, tenant)

    submit(view, new_site_params(%{"upstream_pool_size" => "2000"}))

    assert has_element?(view, "#reverse-site-form-error", "upstream_pool_size")
    assert has_element?(view, "form#reverse-site-form")
    assert stored_sites(tenant) == []
  end
end
