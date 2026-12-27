defmodule AlterneraWeb.ReverseSitesTabClientCertificateTest do
  @moduledoc """
  The **Client Certificate** select and **Client CA bundle (PEM)** textarea
  of the reverse site form (`client_certificate`, `client_ca_pem`): the
  bundle shows only while the mode is not Off, a site saved with a mode and a
  bundle stores both and shows an mTLS badge in the list, Off clears a stored
  bundle, and a mode the resource refuses is named in the form.
  """

  use AlterneraWeb.ConnCase, async: true
  import AlterneraWeb.WorkbenchHelpers, only: [open_workbench: 2]
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Proxy.ReverseSite
  alias Alternera.ReverseProxyTestHelpers

  @select "#p0-reverse-site-form select#p0-reverse-site-client-certificate"
  @textarea "#p0-reverse-site-form textarea#p0-reverse-site-client-ca-pem"

  setup %{conn: conn} do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    admin =
      create_user(%{
        email: "reverse-site-mtls-admin-#{unique_id}@test.com",
        name: "Reverse Site mTLS Admin #{unique_id}",
        current_tenant_id: tenant.id
      })

    {cert, _fixture} = ReverseProxyTestHelpers.create_server_certificate!(tenant)

    {:ok, conn: log_in_user(conn, admin), tenant: tenant, cert: cert}
  end

  # Trimmed, as the resource stores a string attribute.
  defp ca_pem do
    key = X509.PrivateKey.new_ec(:secp256r1)

    X509.Certificate.self_signed(key, "/CN=Test CA", template: :root_ca)
    |> X509.Certificate.to_pem()
    |> String.trim()
  end

  defp open_tab(conn, tenant) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=reverse_sites")
    view
  end

  defp open_new_site_form(conn, tenant) do
    open_workbench(conn, "reverse-site:#{tenant.id}:new")
  end

  defp open_edit_form(conn, tenant, site) do
    open_workbench(conn, "reverse-site:#{tenant.id}:#{site.id}")
  end

  defp create_site(tenant, attrs) do
    tag = System.unique_integer([:positive])

    defaults = %{
      name: "mTLS Site #{tag}",
      hostnames: ["mtls-#{tag}.alternera-test.example"],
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

  defp change(view, params) do
    view
    |> form("form#p0-reverse-site-form", %{"site_form" => params})
    |> render_change()
  end

  # `form/3` refuses a field the rendered form does not have, so every submit
  # below also proves the input exists under this name.
  defp submit(view, params) do
    view
    |> form("form#p0-reverse-site-form", %{"site_form" => params})
    |> render_change()

    view |> element("form#p0-reverse-site-form") |> render_submit()
  end

  defp stored_sites(tenant), do: Ash.read!(ReverseSite, tenant: tenant.id, authorize?: false)

  defp stored(tenant, site),
    do: Ash.get!(ReverseSite, site.id, tenant: tenant.id, authorize?: false)

  test "the new-site form starts Off, with the bundle hidden until a mode is picked", %{
    conn: conn,
    tenant: tenant
  } do
    view = open_new_site_form(conn, tenant)

    assert has_element?(view, @select <> " option[value='off'][selected]")
    assert has_element?(view, @select <> " option[value='optional']")
    assert has_element?(view, @select <> " option[value='required']")
    refute has_element?(view, @textarea)

    change(view, %{"client_certificate" => "optional"})

    assert has_element?(view, @textarea <> "[name='site_form[client_ca_pem]']")
  end

  test "a site created with Optional and a bundle stores both and shows a badge", %{
    conn: conn,
    tenant: tenant,
    cert: cert
  } do
    pem = ca_pem()
    view = open_new_site_form(conn, tenant)

    change(view, %{"client_certificate" => "optional"})

    submit(
      view,
      new_site_params(%{
        "server_certificate_id" => cert.id,
        "client_certificate" => "optional",
        "client_ca_pem" => pem
      })
    )

    refute has_element?(view, "#p0-reverse-site-error")
    assert [%{client_certificate: :optional, client_ca_pem: ^pem} = site] = stored_sites(tenant)

    assert conn
           |> open_tab(tenant)
           |> has_element?("#site-client-certificate-#{site.id}", "mTLS optional")
  end

  test "editing shows the stored mode and bundle, and Required is saved", %{
    conn: conn,
    tenant: tenant,
    cert: cert
  } do
    pem = ca_pem()

    site =
      create_site(tenant, %{
        server_certificate_id: cert.id,
        client_certificate: :optional,
        client_ca_pem: pem
      })

    view = open_edit_form(conn, tenant, site)

    assert has_element?(view, @select <> " option[value='optional'][selected]")
    assert has_element?(view, @textarea, "BEGIN CERTIFICATE")

    submit(view, %{"client_certificate" => "required"})

    assert %{client_certificate: :required, client_ca_pem: ^pem} = stored(tenant, site)

    assert conn
           |> open_tab(tenant)
           |> has_element?("#site-client-certificate-#{site.id}", "mTLS required")
  end

  test "switching to Off on edit clears the stored bundle", %{
    conn: conn,
    tenant: tenant,
    cert: cert
  } do
    site =
      create_site(tenant, %{
        server_certificate_id: cert.id,
        client_certificate: :required,
        client_ca_pem: ca_pem()
      })

    view = open_edit_form(conn, tenant, site)
    change(view, %{"client_certificate" => "off"})
    refute has_element?(view, @textarea)

    submit(view, %{"client_certificate" => "off"})

    assert %{client_certificate: :off, client_ca_pem: nil} = stored(tenant, site)
    refute conn |> open_tab(tenant) |> has_element?("#site-client-certificate-#{site.id}")
  end

  test "a mode without a bundle is refused: the form names the field", %{
    conn: conn,
    tenant: tenant,
    cert: cert
  } do
    view = open_new_site_form(conn, tenant)
    change(view, %{"client_certificate" => "required"})

    submit(
      view,
      new_site_params(%{
        "server_certificate_id" => cert.id,
        "client_certificate" => "required",
        "client_ca_pem" => ""
      })
    )

    assert has_element?(view, "#p0-reverse-site-error", "client_ca_pem")
    assert has_element?(view, "form#p0-reverse-site-form")
    assert stored_sites(tenant) == []
  end

  test "a mode without a server certificate is refused: the form names the field", %{
    conn: conn,
    tenant: tenant
  } do
    view = open_new_site_form(conn, tenant)
    change(view, %{"client_certificate" => "optional"})

    submit(
      view,
      new_site_params(%{"client_certificate" => "optional", "client_ca_pem" => ca_pem()})
    )

    assert has_element?(view, "#p0-reverse-site-error", "only over TLS")
    assert stored_sites(tenant) == []
  end
end
