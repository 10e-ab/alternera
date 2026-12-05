defmodule Alternera.Accounts.EffectiveRoleTest do
  @moduledoc """
  The effective role is the lower of an API key's role and its user's role
  in the tenant, read when it is asked — so a demotion, a disabled
  membership and a lapsed licence all reach keys that already exist.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers,
    only: [create_user: 1, create_tenant: 1, create_membership: 3]

  alias Alternera.Accounts.EffectiveRole
  alias Alternera.Licensing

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
      refute EffectiveRole.at_least?(Alternera.SystemActor.new(), tenant.id, :log_viewer)
      refute EffectiveRole.at_least?(user, "not-a-uuid", :log_viewer)
      refute EffectiveRole.one_of?(user, "not-a-uuid", [:log_viewer])
    end
  end

  describe "an actor carrying its memberships" do
    # `Mcp.ContextReport` reads them once and puts them on its stand-in key
    # (`Checks.ActorRoles.memberships/1`), so every check answers from them.
    defp carrying(user, memberships),
      do: Ash.Resource.put_metadata(user, :memberships, memberships)

    test "answers from the list and reads no row", %{tenant: tenant, user: user} do
      membership = create_membership(user, tenant, "test_admin")
      other = create_tenant(%{})
      actor = carrying(with_key(user, :tenant_admin), [membership])

      reads =
        count_membership_reads(fn ->
          assert {:ok, :test_admin} = EffectiveRole.fetch(actor, tenant.id)
          assert {:ok, %{role: :test_admin}} = EffectiveRole.fetch_standing(actor, tenant.id)
          assert {:ok, nil} = EffectiveRole.fetch(actor, other.id)
          assert EffectiveRole.membership?(user.id, tenant.id, nil, [membership])
          assert EffectiveRole.membership?(user.id, tenant.id, [:test_admin], [membership])
          refute EffectiveRole.membership?(user.id, tenant.id, [:tenant_admin], [membership])
          refute EffectiveRole.membership?(user.id, other.id, nil, [membership])
        end)

      assert reads == 0
    end

    test "a disabled row or another user's in the list is no membership", ctx do
      disabled = ctx.user |> create_membership(ctx.tenant, "tenant_admin") |> disable()
      stranger = create_user(%{})
      foreign = create_membership(stranger, ctx.tenant, "tenant_admin")

      assert {:ok, nil} =
               EffectiveRole.fetch(carrying(ctx.user, [disabled, foreign]), ctx.tenant.id)

      refute EffectiveRole.membership?(ctx.user.id, ctx.tenant.id, nil, [disabled, foreign])
    end

    test "an actor without the list reads the row as before", %{tenant: tenant, user: user} do
      create_membership(user, tenant, "log_viewer")
      assert EffectiveRole.membership?(user.id, tenant.id, nil)
      assert {:ok, :log_viewer} = EffectiveRole.fetch(user, tenant.id)
    end
  end

  # Membership reads this process makes while `fun` runs.
  defp count_membership_reads(fun) do
    me = self()
    id = "effective-role-reads-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      id,
      [:alternera, :repo, :query],
      fn _event, _measurements, %{source: source}, _ ->
        if self() == me and source == "user_tenant_memberships", do: send(me, {id, :read})
      end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach(id)
    end

    count_messages(id, 0)
  end

  defp count_messages(id, n) do
    receive do
      {^id, :read} -> count_messages(id, n + 1)
    after
      0 -> n
    end
  end
end
