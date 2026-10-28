defmodule AlterneraProxy.Accounts.EffectiveRoleTest do
  @moduledoc """
  The effective role is the lower of an API key's role and its user's role
  in the tenant, read when it is asked — so a demotion, a disabled
  membership and a lapsed licence all reach keys that already exist.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers,
    only: [create_user: 1, create_tenant: 1, create_membership: 3]

  alias AlterneraProxy.Accounts.EffectiveRole
  alias AlterneraProxy.Licensing

  setup do
    %{tenant: create_tenant(%{}), user: create_user(%{})}
  end

  defp with_key(user, role),
    do: %{user | __metadata__: Map.put(user.__metadata__, :api_key, %{role: role})}

  defp disable(membership) do
    membership
    |> Ash.Changeset.for_update(:update, %{disabled: true})
    |> Ash.update!(authorize?: false)
  end

  describe "a signed-in user" do
    test "acts with the membership's role", %{tenant: tenant} do
      for role <- [:log_viewer, :test_admin, :tenant_admin] do
        user = create_user(%{})
        create_membership(user, tenant, to_string(role))
        assert {:ok, ^role} = EffectiveRole.fetch(user, tenant.id)
      end
    end

    test "has no role without a membership, or with a disabled one", ctx do
      assert {:ok, nil} = EffectiveRole.fetch(ctx.user, ctx.tenant.id)

      ctx.user |> create_membership(ctx.tenant, "tenant_admin") |> disable()
      assert {:ok, nil} = EffectiveRole.fetch(ctx.user, ctx.tenant.id)
    end

    test "is a super admin only under the licensed bypass", %{tenant: tenant} do
      admin = create_user(%{is_super_admin: true})
      create_membership(admin, tenant, "log_viewer")

      Licensing.put_test_override(:features, %{super_admin_bypass: false})
      assert {:ok, :log_viewer} = EffectiveRole.fetch(admin, tenant.id)
      assert {:ok, nil} = EffectiveRole.fetch(admin, nil)

      Licensing.put_test_override(:features, %{super_admin_bypass: true})
      assert {:ok, :super_admin} = EffectiveRole.fetch(admin, tenant.id)
      assert {:ok, :super_admin} = EffectiveRole.fetch(admin, nil)
    end
  end

  describe "an API key" do
    test "is bounded by its own role", %{tenant: tenant, user: user} do
      create_membership(user, tenant, "tenant_admin")

      assert {:ok, :log_viewer} = EffectiveRole.fetch(with_key(user, :log_viewer), tenant.id)
      assert {:ok, :tenant_admin} = EffectiveRole.fetch(with_key(user, :tenant_admin), tenant.id)
    end

    test "is bounded by its user's current membership", %{tenant: tenant, user: user} do
      membership = create_membership(user, tenant, "test_admin")
      key = with_key(user, :tenant_admin)

      assert {:ok, :test_admin} = EffectiveRole.fetch(key, tenant.id)

      disable(membership)
      assert {:ok, nil} = EffectiveRole.fetch(key, tenant.id)
    end

    test "a super-admin key needs its user's licensed bypass", %{tenant: tenant} do
      admin = create_user(%{is_super_admin: true})
      key = with_key(admin, :super_admin)

      Licensing.put_test_override(:features, %{super_admin_bypass: false})
      assert {:ok, nil} = EffectiveRole.fetch(key, tenant.id)

      create_membership(admin, tenant, "tenant_admin")
      assert {:ok, :tenant_admin} = EffectiveRole.fetch(key, tenant.id)

      Licensing.put_test_override(:features, %{super_admin_bypass: true})
      assert {:ok, :super_admin} = EffectiveRole.fetch(key, tenant.id)
    end

    test "a key with an unknown role has none", %{tenant: tenant, user: user} do
      create_membership(user, tenant, "tenant_admin")
      assert {:ok, nil} = EffectiveRole.fetch(with_key(user, :owner), tenant.id)
    end
  end

  describe "at_least?/3 and one_of?/3" do
    test "compare by rank, and a super admin is one of anything", %{tenant: tenant, user: user} do
      create_membership(user, tenant, "test_admin")

      assert EffectiveRole.at_least?(user, tenant.id, :log_viewer)
      assert EffectiveRole.at_least?(user, tenant.id, :test_admin)
      refute EffectiveRole.at_least?(user, tenant.id, :tenant_admin)

      assert EffectiveRole.one_of?(user, tenant.id, [:test_admin])
      refute EffectiveRole.one_of?(user, tenant.id, [:tenant_admin])

      admin = create_user(%{is_super_admin: true})
      Licensing.put_test_override(:features, %{super_admin_bypass: true})
      assert EffectiveRole.one_of?(admin, tenant.id, [:log_viewer])
    end

    test "fail closed", %{tenant: tenant, user: user} do
      refute EffectiveRole.at_least?(nil, tenant.id, :log_viewer)
      refute EffectiveRole.at_least?(AlterneraProxy.SystemActor.new(), tenant.id, :log_viewer)
      refute EffectiveRole.at_least?(user, "not-a-uuid", :log_viewer)
      refute EffectiveRole.one_of?(user, "not-a-uuid", [:log_viewer])
    end
  end
end
