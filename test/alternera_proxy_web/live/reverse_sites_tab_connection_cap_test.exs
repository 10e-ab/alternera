defmodule AlterneraProxyWeb.ReverseSitesTabConnectionCapTest do
  @moduledoc """
  The **Max connections** input of the reverse site form
  (`max_concurrent_connections`): optional, empty means no cap of the site's
  own, a stored cap shows when editing and emptying the box clears it, and a
  value the resource refuses is named in the form.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.ReverseSite

  @input "#reverse-site-form input#reverse-site-max-connections"

  setup %{conn: conn} do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    admin =
      create_user(%{
        email: "reverse-site-cap-admin-#{unique_id}@test.com",
        name: "Reverse Site Cap Admin #{unique_id}",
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
      name: "Capped Site #{tag}",
      hostnames: ["capped-#{tag}.alternera-test.example"],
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

  defp stored_sites(tenant) do
    Ash.read!(ReverseSite, tenant: tenant.id, authorize?: false)
  end

  defp stored(tenant, site) do
    Ash.get!(ReverseSite, site.id, tenant: tenant.id, authorize?: false)
  end

  test "the new-site form has an empty, optional number input starting at 1", %{
    conn: conn,
    tenant: tenant
  } do
    view = open_new_site_form(conn, tenant)

    assert has_element?(
             view,
             @input <>
               "[type='number'][name='site_form[max_concurrent_connections]'][min='1']"
           )

    refute has_element?(view, @input <> "[required]")
    refute has_element?(view, @input <> "[value]:not([value=''])")
    assert has_element?(view, "#reverse-site-form label[for='reverse-site-max-connections']")
  end

  test "a site created with a cap stores it", %{conn: conn, tenant: tenant} do
    view = open_new_site_form(conn, tenant)

    submit(view, new_site_params(%{"max_concurrent_connections" => "25"}))

    refute has_element?(view, "form#reverse-site-form")
    assert [%{max_concurrent_connections: 25}] = stored_sites(tenant)
  end

  test "a site created with the box left empty has no cap", %{conn: conn, tenant: tenant} do
    view = open_new_site_form(conn, tenant)

    submit(view, new_site_params(%{"max_concurrent_connections" => ""}))

    refute has_element?(view, "form#reverse-site-form")
    assert [%{max_concurrent_connections: nil}] = stored_sites(tenant)
  end

  test "editing shows the stored cap, and emptying the box clears it", %{
    conn: conn,
    tenant: tenant
  } do
    site = create_site(tenant, %{max_concurrent_connections: 40})
    view = open_edit_form(conn, tenant, site)

    assert has_element?(view, @input <> "[value='40']")

    submit(view, %{"max_concurrent_connections" => ""})

    refute has_element?(view, "form#reverse-site-form")
    assert stored(tenant, site).max_concurrent_connections == nil
  end

  test "editing changes a stored cap", %{conn: conn, tenant: tenant} do
    site = create_site(tenant, %{max_concurrent_connections: 40})
    view = open_edit_form(conn, tenant, site)

    submit(view, %{"max_concurrent_connections" => "7"})

    assert stored(tenant, site).max_concurrent_connections == 7
  end

  test "0 is refused: the form names the field and nothing is created", %{
    conn: conn,
    tenant: tenant
  } do
    view = open_new_site_form(conn, tenant)

    submit(view, new_site_params(%{"max_concurrent_connections" => "0"}))

    assert has_element?(view, "#reverse-site-form-error", "max_concurrent_connections")
    assert has_element?(view, "form#reverse-site-form")
    assert stored_sites(tenant) == []
  end

  test "a negative value on edit is refused and the stored cap stays", %{
    conn: conn,
    tenant: tenant
  } do
    site = create_site(tenant, %{max_concurrent_connections: 40})
    view = open_edit_form(conn, tenant, site)

    submit(view, %{"max_concurrent_connections" => "-3"})

    assert has_element?(view, "#reverse-site-form-error", "max_concurrent_connections")
    assert has_element?(view, "form#reverse-site-form")
    assert stored(tenant, site).max_concurrent_connections == 40
  end
end
