defmodule AlterneraProxyWeb.TenantShow.SettingsTabSaveErrorsTest do
  @moduledoc """
  A refused settings save used to render the literal "Unknown error": the
  formatter matched an `Ash.Changeset`, but `Tenant.update/3` returns an
  `Ash.Error.Invalid`. The section now shows the real reason.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  test "a validation failure is named in the card, not 'Unknown error'", %{
    conn: conn,
    tenant: tenant
  } do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=settings")

    # No inbound protocols at all (only the chip group's empty marker) — the
    # resource refuses an empty list. Sent straight to the component so the
    # DOM's ticked chips are not merged in.
    html =
      view
      |> with_target("#settings-tab")
      |> render_submit("save", %{"form" => %{"allowed_inbound_protocols" => [""]}})

    assert html =~ "must not be empty"
    assert has_element?(view, "#edit-proxy-form-error", "must not be empty")
    refute html =~ "Unknown error"
  end
end
