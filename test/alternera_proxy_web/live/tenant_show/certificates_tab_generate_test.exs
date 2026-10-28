defmodule AlterneraProxyWeb.TenantShow.CertificatesTabGenerateTest do
  @moduledoc """
  Generate New on the Certificates tab passed the chosen key size and validity
  to openssl but never stored them (nor the fingerprint, serial or subject), so
  every UI-generated CA carried the resource defaults of 2048 bits and 365 days
  in the API and MCP output.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.SSL.TenantCertificate

  setup do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    admin =
      create_user(%{
        email: "cert-gen-admin-#{unique_id}@test.com",
        name: "Cert Gen Admin #{unique_id}",
        current_tenant_id: tenant.id
      })

    {:ok, tenant: tenant, admin: admin, unique_id: unique_id}
  end

  test "the generated CA stores the key size, validity and derived metadata", %{
    conn: conn,
    tenant: tenant,
    admin: admin,
    unique_id: unique_id
  } do
    name = "Generated CA #{unique_id}"
    conn = log_in_user(conn, admin)
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=certificates")
    view |> element("button[phx-click='show_generate_cert_form']") |> render_click()

    view
    |> form("#generate-cert-form", %{
      "certificate" => %{
        "name" => name,
        "organization" => "Acme",
        "country" => "SE",
        "state" => "Stockholm",
        "city" => "Stockholm",
        "validity_days" => "30",
        "key_size" => "4096",
        "description" => "generated in a test"
      }
    })
    |> render_submit()

    assert [cert] =
             Ash.read!(TenantCertificate, tenant: tenant.id, authorize?: false)
             |> Enum.filter(&(&1.name == name))

    assert cert.key_size == 4096
    assert cert.validity_days == 30
    assert is_binary(cert.fingerprint) and cert.fingerprint != ""
    assert is_binary(cert.serial_number) and cert.serial_number != ""
    assert cert.subject_info["O"] == "Acme"
    assert cert.common_name == "Acme Root CA"
    assert DateTime.diff(cert.valid_until, cert.valid_from, :day) in 29..31
  end
end
