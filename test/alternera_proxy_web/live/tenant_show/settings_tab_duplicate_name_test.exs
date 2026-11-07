defmodule AlterneraProxyWeb.TenantShow.SettingsTabDuplicateNameTest do
  @moduledoc """
  A duplicate tenant name used to surface as "An unexpected error occurred":
  the unique index was named `tenants_name_index`, so AshPostgres could not
  map the violation to the `:unique_name` identity. With the index renamed
  the Overview page names the field and the reason.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant

  setup %{conn: conn} do
    tenant = create_tenant()
    other = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant, other: other}
  end

  test "renaming a tenant to a name in use is refused by name", %{
    conn: conn,
    tenant: tenant,
    other: other
  } do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=overview")

    html =
      view
      |> form("#tenant-settings-form", %{"form" => %{"name" => other.name}})
      |> render_submit()

    assert html =~ "has already been taken"
    assert has_element?(view, "#settings-error-basic", "has already been taken")
    refute html =~ "unexpected error"
    assert Ash.get!(Tenant, tenant.id, authorize?: false).name == tenant.name
  end

  test "the resource reports the identity, not an unknown error" do
    tenant = create_tenant()
    other = create_tenant()

    assert {:error, %Ash.Error.Invalid{errors: [error]}} =
             Tenant.update(tenant, %{name: other.name}, authorize?: false)

    assert error.field == :name
    assert Exception.message(error) =~ "has already been taken"
  end
end
