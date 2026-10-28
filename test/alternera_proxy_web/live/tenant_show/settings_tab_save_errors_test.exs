defmodule AlterneraProxyWeb.TenantShow.SettingsTabSaveErrorsTest do
  @moduledoc """
  A refused settings save used to render the literal "Unknown error": the
  formatter matched an `Ash.Changeset`, but `Tenant.update/3` returns an
  `Ash.Error.Invalid`. The card now shows the real reason.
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
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

    view
    |> element("button[phx-click='edit_section'][phx-value-section='proxy']")
    |> render_click()

    # No inbound protocols at all — the resource refuses an empty list. Sent
    # straight to the component so the DOM's ticked boxes are not merged in.
    html =
      view
      |> with_target("#settings-tab")
      |> render_submit("save_section", %{
        "form" => %{
          "allowed_outbound_protocols" => ["http1", "https1"],
          "recording_mode" => "record_all",
          "retry_policy" => "safe"
        }
      })

    assert html =~ "must not be empty"
    refute html =~ "Unknown error"
  end
end
