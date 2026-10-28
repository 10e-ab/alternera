defmodule AlterneraProxyWeb.SettingsCertificatesGuideNamesTest do
  @moduledoc """
  The install guide told macOS and iOS users to look for "AlterneraProxy Root
  CA" and gave Windows a hard-coded AlterneraProxy-CA.crt, while the CA and the
  downloaded file carry the tenant CA's own name.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.SSL.TenantCertificate

  test "the guide names the tenant's CA and its download file", %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    system = AlterneraProxy.SystemActor.new()

    cert =
      TenantCertificate.create!(
        %{tenant_id: tenant.id, name: "Acme Trust Root", cert_type: :generated},
        actor: system,
        tenant: tenant.id
      )

    {:ok, _} = TenantCertificate.activate(cert, actor: system)

    {:ok, view, _html} = live(log_in_user(conn, user), "/settings?settings_tab=certificates")
    view |> element("button[phx-click='toggle_install_guide']") |> render_click()

    macos = render(view)
    assert macos =~ "find <strong>Acme Trust Root</strong>"
    refute macos =~ "AlterneraProxy Root CA"

    view
    |> element("button[phx-click='select_install_tab'][phx-value-tab='windows']")
    |> render_click()

    windows = render(view)
    assert windows =~ "Downloads\\Acme-Trust-Root-CA.crt"
    refute windows =~ "AlterneraProxy-CA.crt"
  end
end
