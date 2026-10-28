defmodule AlterneraProxyWeb.TenantShow.SslVerificationPlaceholdersTest do
  @moduledoc """
  The skip-list and CA-upload textareas on the SSL Verification tab had
  placeholders written as `"a\\nb"` HEEx attribute strings, which render the
  backslash-n verbatim on one line.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  test "multi-line placeholders carry real line breaks", %{conn: conn} do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    admin =
      create_user(%{
        email: "ssl-placeholder-admin-#{unique_id}@test.com",
        name: "SSL Placeholder Admin #{unique_id}",
        current_tenant_id: tenant.id
      })

    conn = log_in_user(conn, admin)
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=ssl_verification")

    html = render(view)
    refute html =~ "\\n"

    assert view |> element("#hostnames") |> render() =~
             "placeholder=\"*.dev.example.com\ntest.local\""

    assert view |> element("#ca_cert_pem") |> render() =~
             "-----BEGIN CERTIFICATE-----\n...\n-----END"
  end
end
