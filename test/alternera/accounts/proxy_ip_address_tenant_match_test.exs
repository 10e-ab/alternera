defmodule Alternera.Accounts.ProxyIpAddressTenantMatchTest do
  @moduledoc """
  A `ProxyIpAddress` row names both a tenant and a client, and the user
  has to be one of that tenant's: the row's tenant decides who may manage it,
  the user's decides whose authentication it feeds.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Accounts.ProxyIpAddress
  alias Alternera.SystemActor

  setup do
    %{tenant_a: create_tenant(%{}), tenant_b: create_tenant(%{})}
  end

  defp create_ip(actor, client_id, tenant_id) do
    ProxyIpAddress.create(
      %{
        client_id: client_id,
        tenant_id: tenant_id,
        ip_address: "10.#{rem(System.unique_integer([:positive]), 250)}.78.#{:rand.uniform(250)}"
      },
      actor: actor,
      tenant: tenant_id
    )
  end

  test "a client of another tenant is refused with an error on client_id", ctx do
    user_b = create_client(ctx.tenant_b)

    assert {:error, %Ash.Error.Invalid{errors: errors}} =
             create_ip(SystemActor.new(), user_b.id, ctx.tenant_a.id)

    assert Enum.any?(errors, &(Map.get(&1, :field) == :client_id))
  end

  test "a client of the row's own tenant is accepted", ctx do
    user_b = create_client(ctx.tenant_b)

    assert {:ok, %ProxyIpAddress{}} = create_ip(SystemActor.new(), user_b.id, ctx.tenant_b.id)
  end
end
