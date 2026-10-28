defmodule AlterneraProxyWeb.TenantShow.ApiTabSuperAdminKeyActionsTest do
  @moduledoc """
  Change Role and Delete on a tenant-less super-admin key were rendered for
  any super admin, while the handlers behind them required the
  `super_admin_bypass` gate. The buttons now follow the same rule; without
  the gate the tab does not load those keys at all.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.ApiKey

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{is_super_admin: true, current_tenant_id: tenant.id})

    key =
      ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: admin.id,
          name: "Installation Key",
          role: :super_admin,
          expires_at: DateTime.add(DateTime.utc_now(), 30, :day)
        },
        authorize?: false
      )
      |> Ash.create!()

    %{conn: log_in_user(conn, admin), tenant: tenant, key: key}
  end

  defp put_bypass(enabled) do
    global = Application.get_env(:alternera_proxy, :features, %{})

    AlterneraProxy.Licensing.put_test_override(
      :features,
      Map.put(global, :super_admin_bypass, enabled)
    )
  end

  test "with the gate the key row offers Change Role and Delete", %{
    conn: conn,
    tenant: tenant,
    key: key
  } do
    put_bypass(true)
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=api")

    assert render(view) =~ "Installation Key"

    assert has_element?(
             view,
             "button[phx-click='edit_api_key_role'][phx-value-api-key-id='#{key.id}']"
           )

    assert has_element?(
             view,
             "button[phx-click='delete_api_key'][phx-value-api-key-id='#{key.id}']"
           )
  end

  test "without the gate the key is not listed", %{conn: conn, tenant: tenant, key: key} do
    put_bypass(false)
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=api")

    refute render(view) =~ "Installation Key"
    refute has_element?(view, "button[phx-value-api-key-id='#{key.id}']")
  end
end
