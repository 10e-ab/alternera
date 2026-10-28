defmodule AlterneraProxyWeb.SettingsCertificatesNoCaLinkTest do
  @moduledoc """
  The "No active CA" card pointed at the Tenant Certificates section below,
  which only downloads and is hidden while the tenant has no certificate at
  all. It now links to the tenant's Certificates tab, where a CA is made.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  test "the card links to the tenant's Certificates tab", %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    {:ok, view, html} = live(log_in_user(conn, user), "/settings?settings_tab=certificates")

    assert html =~ "No active CA"
    refute html =~ "section below"

    assert view
           |> element("#no-active-ca-certificates-link")
           |> render() =~ "/tenants/#{tenant.id}?tenants_tab=certificates"
  end
end
