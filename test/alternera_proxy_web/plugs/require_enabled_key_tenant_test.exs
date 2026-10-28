defmodule AlterneraProxyWeb.Plugs.RequireEnabledKeyTenantTest do
  @moduledoc """
  Disable Tenant used to disable the tenant's API keys, so a key of a
  disabled tenant failed authentication on `/api/system` and `/api/test`.
  The cascade is gone and those routes name no tenant of their own, so the
  `:tenant_api` pipeline refuses the key by its binding instead.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import AlterneraProxy.TestHelpers

  setup do
    tenant = create_tenant()
    # create_user/1 adds the membership for the current tenant it is given.
    user = create_user(%{current_tenant_id: tenant.id})
    %{tenant: tenant, user: user}
  end

  defp with_key(conn, user, tenant) do
    key = create_api_key(user, tenant)
    put_req_header(conn, "authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")
  end

  defp set_disabled(tenant, disabled) do
    Ash.update!(tenant, %{disabled: disabled}, action: :update, authorize?: false)
  end

  test "a key is refused while its tenant is disabled and works again once it is enabled",
       %{conn: conn, tenant: tenant, user: user} do
    conn = with_key(conn, user, tenant)
    assert json_response(get(conn, "/api/system/health"), 200)

    tenant = set_disabled(tenant, true)

    assert %{"error" => "This tenant is disabled"} =
             json_response(get(conn, "/api/system/health"), 403)

    set_disabled(tenant, false)
    assert json_response(get(conn, "/api/system/health"), 200)
  end

  test "only the disabled tenant's keys are refused", %{conn: conn, tenant: tenant, user: user} do
    other = create_tenant()
    create_membership(user, other)
    set_disabled(tenant, true)

    assert json_response(get(with_key(conn, user, other), "/api/system/health"), 200)
  end
end
