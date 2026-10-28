defmodule AlterneraProxy.Accounts.ProxyIpAddressTenantMatchTest do
  @moduledoc """
  A `ProxyIpAddress` row names both a tenant and a proxy user, and the user
  has to be one of that tenant's: the row's tenant decides who may manage it,
  the user's decides whose authentication it feeds.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.ProxyIpAddress
  alias AlterneraProxy.SystemActor

  setup do
    %{tenant_a: create_tenant(%{}), tenant_b: create_tenant(%{})}
  end

  defp create_ip(actor, proxy_user_id, tenant_id) do
    ProxyIpAddress.create(
      %{
        proxy_user_id: proxy_user_id,
        tenant_id: tenant_id,
        ip_address: "10.#{rem(System.unique_integer([:positive]), 250)}.78.#{:rand.uniform(250)}"
      },
      actor: actor,
      tenant: tenant_id
    )
  end

  test "a proxy user of another tenant is refused with an error on proxy_user_id", ctx do
    user_b = create_proxy_user(ctx.tenant_b)

    assert {:error, %Ash.Error.Invalid{errors: errors}} =
             create_ip(SystemActor.new(), user_b.id, ctx.tenant_a.id)

    assert Enum.any?(errors, &(Map.get(&1, :field) == :proxy_user_id))
  end

  test "a proxy user of the row's own tenant is accepted", ctx do
    user_b = create_proxy_user(ctx.tenant_b)

    assert {:ok, %ProxyIpAddress{}} = create_ip(SystemActor.new(), user_b.id, ctx.tenant_b.id)
  end
end
