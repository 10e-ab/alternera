defmodule AlterneraProxyWeb.TenantShow.SettingsTabDecompressionTest do
  @moduledoc """
  Unticking Enable Response Decompression and then changing any other field
  used to re-tick the box: the form was seeded with a boolean while a change
  event replaces the form data with string params. The box now posts a
  hidden "false" when unticked and follows the submitted value like the
  other checkboxes.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  test "an unticked box stays unticked across a change event and saves as off", %{
    conn: conn,
    tenant: tenant
  } do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=settings")

    box = "#tenant-settings-form input[name='form[enable_response_decompression]']"
    assert has_element?(view, box <> "[checked]")

    view
    |> form("#tenant-settings-form", %{"form" => %{"enable_response_decompression" => "false"}})
    |> render_change()

    refute has_element?(view, box <> "[checked]")

    # Another field changes; the box, unticked, posts its hidden "false".
    view
    |> form("#tenant-settings-form", %{"form" => %{"retry_policy" => "idempotent"}})
    |> render_change()

    refute has_element?(view, box <> "[checked]")

    view |> form("#tenant-settings-form") |> render_submit()

    assert Ash.get!(Tenant, tenant.id, authorize?: false).enable_response_decompression == false
  end
end
