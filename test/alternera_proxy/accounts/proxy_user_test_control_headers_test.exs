defmodule AlterneraProxy.Accounts.ProxyUserTestControlHeadersTest do
  @moduledoc """
  `test_control_headers` is the per-proxy-user opt-in for the
  `ALTERNERA-PROXY-TEST-CREATE/-UPDATE/-DELETE` request headers.
  `TestControlAccess.allowed?/2` is the one read the proxy path makes.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers, only: [create_tenant: 1, create_proxy_user: 2]

  alias AlterneraProxy.Accounts.ProxyUser
  alias AlterneraProxy.Testing.TestControlAccess

  setup do
    %{tenant: create_tenant(%{})}
  end

  defp update!(user, attrs) do
    user
    |> Ash.Changeset.for_update(:update, attrs, authorize?: false)
    |> Ash.update!(authorize?: false)
  end

  describe "the attribute" do
    test "is false when a proxy user is created without it", %{tenant: tenant} do
      assert create_proxy_user(tenant, %{}).test_control_headers == false
    end

    test "can be set on create", %{tenant: tenant} do
      user = create_proxy_user(tenant, %{test_control_headers: true})
      assert user.test_control_headers == true
    end

    test "can be set and cleared on update", %{tenant: tenant} do
      user = create_proxy_user(tenant, %{})

      user = update!(user, %{test_control_headers: true})
      assert user.test_control_headers == true
      assert Ash.get!(ProxyUser, user.id, authorize?: false).test_control_headers == true

      user = update!(user, %{test_control_headers: false})
      assert user.test_control_headers == false
      assert Ash.get!(ProxyUser, user.id, authorize?: false).test_control_headers == false
    end

    test "an update that omits it leaves it unchanged", %{tenant: tenant} do
      user = create_proxy_user(tenant, %{test_control_headers: true})
      user = update!(user, %{display_name: "Renamed"})
      assert user.test_control_headers == true
    end
  end

  describe "TestControlAccess.allowed?/2" do
    test "is true for an active, opted-in user of the tenant", %{tenant: tenant} do
      user = create_proxy_user(tenant, %{test_control_headers: true})
      assert TestControlAccess.allowed?(user.id, tenant.id) == true
    end

    test "is false for a user that has not opted in", %{tenant: tenant} do
      user = create_proxy_user(tenant, %{})
      assert TestControlAccess.allowed?(user.id, tenant.id) == false
    end

    test "is false again once the flag is cleared", %{tenant: tenant} do
      user = create_proxy_user(tenant, %{test_control_headers: true})
      update!(user, %{test_control_headers: false})
      assert TestControlAccess.allowed?(user.id, tenant.id) == false
    end

    test "is false for an inactive user", %{tenant: tenant} do
      user = create_proxy_user(tenant, %{test_control_headers: true, active: false})
      assert TestControlAccess.allowed?(user.id, tenant.id) == false
    end

    test "is false for another tenant's id", %{tenant: tenant} do
      other = create_tenant(%{})
      user = create_proxy_user(tenant, %{test_control_headers: true})
      assert TestControlAccess.allowed?(user.id, other.id) == false
    end

    test "is false for nil ids and unknown ids", %{tenant: tenant} do
      user = create_proxy_user(tenant, %{test_control_headers: true})

      assert TestControlAccess.allowed?(nil, tenant.id) == false
      assert TestControlAccess.allowed?(user.id, nil) == false
      assert TestControlAccess.allowed?(nil, nil) == false
      assert TestControlAccess.allowed?(Ecto.UUID.generate(), tenant.id) == false
    end
  end
end
