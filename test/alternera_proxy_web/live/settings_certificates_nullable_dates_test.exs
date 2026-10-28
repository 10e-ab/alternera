defmodule AlterneraProxyWeb.SettingsCertificatesNullableDatesTest do
  @moduledoc """
  The Tenant Certificates list formatted a certificate's validity dates
  without guarding nil, so a row without them crashed the whole tab.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.SSL.TenantCertificate

  test "a certificate without dates renders with dashes", %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    TenantCertificate.create!(
      %{tenant_id: tenant.id, name: "Dateless CA", cert_type: :uploaded},
      actor: AlterneraProxy.SystemActor.new(),
      tenant: tenant.id
    )

    {:ok, _view, html} = live(log_in_user(conn, user), "/settings?settings_tab=certificates")

    assert html =~ "Dateless CA"
    assert html =~ "Valid: — - —"
  end
end
