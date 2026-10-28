defmodule AlterneraProxy.Proxy.RelayClientAddressAccessTest do
  @moduledoc """
  `relay_client_address` is the per-proxy-user permission to assert the end
  client's address on a relay channel (`rpsr/1`). `allowed?/2` is the one
  read the relay path makes.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers, only: [create_tenant: 1, create_proxy_user: 2]

  alias AlterneraProxy.Accounts.ProxyUser
  alias AlterneraProxy.Proxy.RelayClientAddressAccess

  setup do
    %{tenant: create_tenant(%{})}
  end

  describe "the attribute" do
    test "is false by default, can be set on create and cleared on update", %{tenant: tenant} do
      assert create_proxy_user(tenant, %{}).relay_client_address == false

      user = create_proxy_user(tenant, %{relay_client_address: true})
      assert user.relay_client_address == true

      user =
        user
        |> Ash.Changeset.for_update(:update, %{relay_client_address: false}, authorize?: false)
        |> Ash.update!(authorize?: false)

      assert user.relay_client_address == false
      assert Ash.get!(ProxyUser, user.id, authorize?: false).relay_client_address == false
    end
  end

  describe "allowed?/2" do
    test "is false when the flag is off", %{tenant: tenant} do
      user = create_proxy_user(tenant, %{})
      assert RelayClientAddressAccess.allowed?(user.id, tenant.id) == false
    end

    test "is true for an active user of the tenant with the flag on", %{tenant: tenant} do
      user = create_proxy_user(tenant, %{relay_client_address: true})
      assert RelayClientAddressAccess.allowed?(user.id, tenant.id) == true
    end

    test "is false for an inactive user", %{tenant: tenant} do
      user = create_proxy_user(tenant, %{relay_client_address: true, active: false})
      assert RelayClientAddressAccess.allowed?(user.id, tenant.id) == false
    end

    test "is false for another tenant's id", %{tenant: tenant} do
      other = create_tenant(%{})
      user = create_proxy_user(tenant, %{relay_client_address: true})
      assert RelayClientAddressAccess.allowed?(user.id, other.id) == false
    end

    test "is false for nil and unknown ids", %{tenant: tenant} do
      user = create_proxy_user(tenant, %{relay_client_address: true})

      assert RelayClientAddressAccess.allowed?(nil, tenant.id) == false
      assert RelayClientAddressAccess.allowed?(user.id, nil) == false
      assert RelayClientAddressAccess.allowed?(nil, nil) == false
      assert RelayClientAddressAccess.allowed?(Ecto.UUID.generate(), tenant.id) == false
    end
  end
end
