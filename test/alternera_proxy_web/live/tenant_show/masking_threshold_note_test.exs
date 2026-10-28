defmodule AlterneraProxyWeb.TenantShow.MaskingThresholdNoteTest do
  @moduledoc """
  The masking and redaction info boxes used to send the reader to the
  Storage & Buffer Tuning card for the inline threshold; that threshold is
  installation config, not a tenant field.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  test "the large-payload notes name the installation setting", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

    # The info box belongs to the masking edit form.
    view
    |> element("button[phx-click='edit_section'][phx-value-section='masking']")
    |> render_click()

    html = render(view)

    assert html =~ "ALTERNERA_PROXY_BODY_INLINE_THRESHOLD_BYTES"
    refute html =~ "configurable in Storage &amp; Buffer Tuning"
  end
end
