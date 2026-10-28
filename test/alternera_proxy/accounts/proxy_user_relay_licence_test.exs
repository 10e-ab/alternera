defmodule AlterneraProxy.Accounts.ProxyUserRelayLicenceTest do
  @moduledoc """
  A proxy user that may assert the end client's address
  (`relay_client_address`) is part of the licensed secure relay. The
  proxy-users tab gated the switch on `secure_relay`; the resource did not,
  so the JSON:API and MCP turned it on without the licence. Turning it off
  stays possible after a lapse.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Licensing

  setup do
    tenant = create_tenant()
    admin = create_user(%{})
    create_membership(admin, tenant, "tenant_admin")
    proxy_user = create_proxy_user(tenant)
    %{tenant: tenant, admin: admin, proxy_user: proxy_user}
  end

  defp set_relay(proxy_user, value, admin, tenant) do
    proxy_user
    |> Ash.Changeset.for_update(:update, %{relay_client_address: value})
    |> Ash.update(actor: admin, tenant: tenant.id)
  end

  test "without the licence it cannot be turned on", ctx do
    Licensing.put_test_override(:features, %{secure_relay: false})

    assert {:error, %Ash.Error.Forbidden{}} =
             set_relay(ctx.proxy_user, true, ctx.admin, ctx.tenant)
  end

  test "with it, it can; and it can always be turned off", ctx do
    Licensing.put_test_override(:features, %{secure_relay: true})
    assert {:ok, on} = set_relay(ctx.proxy_user, true, ctx.admin, ctx.tenant)

    Licensing.put_test_override(:features, %{secure_relay: false})
    assert {:ok, %{relay_client_address: false}} = set_relay(on, false, ctx.admin, ctx.tenant)
  end
end
