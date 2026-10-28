defmodule AlterneraProxyWeb.UserApiKeyEditTest do
  @moduledoc """
  The Edit dialog on Settings → API & Integration submitted the key's tenant,
  which the update action does not accept, so every save failed. The tenant
  is now shown read-only and only the name, role and default tenant are sent.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.ApiKey

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    key = create_api_key(user, tenant, %{name: "Before", role: :log_viewer})

    {:ok, view, _html} = live(log_in_user(conn, user), "/settings?settings_tab=api")

    view
    |> element("button[phx-click='edit_api_key'][phx-value-api-key-id='#{key.id}']")
    |> render_click()

    %{view: view, key: key, tenant: tenant}
  end

  test "the dialog shows the tenant read-only", %{view: view, tenant: tenant} do
    assert has_element?(view, "#edit_api_key_tenant", tenant.name)
    refute has_element?(view, "select[name='edit_api_key[tenant_id]']")
    refute has_element?(view, "input[name='edit_api_key[tenant_id]']")
  end

  test "saving a new name and role succeeds", %{view: view, key: key, tenant: tenant} do
    view
    |> form("form#edit-api-key-form", %{
      "edit_api_key" => %{"name" => "After", "role" => "test_admin"}
    })
    |> render_submit()

    refute has_element?(view, "form#edit-api-key-form")
    assert_push_event(view, "notification", %{type: "success"})

    updated = Ash.get!(ApiKey, key.id, authorize?: false, tenant: tenant.id)
    assert updated.name == "After"
    assert updated.role == :test_admin
    assert updated.tenant_id == tenant.id
  end
end
