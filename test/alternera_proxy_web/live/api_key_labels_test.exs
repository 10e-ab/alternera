defmodule AlterneraProxyWeb.ApiKeyLabelsTest do
  @moduledoc """
  The account page called a revoked key "Revoked" while the tenant page called
  it "Disabled", and both lists shortened the Administrator role to "Admin"
  while the role selects spelled it out. Both lists now say Disabled and
  Administrator.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    user
    |> create_api_key(tenant, %{name: "Admin Key", role: :tenant_admin})
    |> Ash.update!(%{disabled: true}, authorize?: false, tenant: tenant.id)

    %{conn: log_in_user(conn, user), tenant: tenant}
  end

  test "the account page shows Disabled and Administrator", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/settings?settings_tab=api")

    assert html =~ ~r/>\s*Administrator\s*</
    assert html =~ ~r/>\s*Disabled\s*</
    refute html =~ ~r/>\s*Revoked\s*</
  end

  test "the tenant page shows Disabled and Administrator", %{conn: conn, tenant: tenant} do
    {:ok, _view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=api")

    assert html =~ ~r/>\s*Administrator\s*</
    assert html =~ ~r/>\s*Disabled\s*</
  end
end
