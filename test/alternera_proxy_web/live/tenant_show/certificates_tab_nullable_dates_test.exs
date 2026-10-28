defmodule AlterneraProxyWeb.TenantShow.CertificatesTabNullableDatesTest do
  @moduledoc """
  The Certificates tab's details modal formatted a certificate's validity
  dates without guarding nil, so opening Details on an uploaded certificate
  without them crashed the LiveView.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.SSL.TenantCertificate

  test "details of a certificate without dates render with dashes", %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    cert =
      TenantCertificate.create!(
        %{tenant_id: tenant.id, name: "Dateless CA", cert_type: :uploaded},
        actor: AlterneraProxy.SystemActor.new(),
        tenant: tenant.id
      )

    {:ok, view, _html} =
      live(log_in_user(conn, user), "/tenants/#{tenant.id}?tenants_tab=certificates")

    html =
      view
      |> element("button[phx-click='view_cert_details'][phx-value-id='#{cert.id}']")
      |> render_click()

    assert html =~ ~r/Valid From:<\/span>\s*<span[^>]*>\s*—\s*<\/span>/
    assert html =~ ~r/Valid Until:<\/span>\s*<span[^>]*>\s*—\s*<\/span>/
  end
end
