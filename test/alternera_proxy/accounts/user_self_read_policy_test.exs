defmodule AlterneraProxy.Accounts.UserSelfReadPolicyTest do
  @moduledoc """
  Regression tests for the User policy block on a Free-tier installation.

  Two stacked defects made the profile/security tab fail with "Failed to load
  user data", which in turn made password changes impossible:

  1. A `policy always() do forbid_if always() end` "default deny" block sat at
     the bottom of `User`'s policies. Every applicable policy must pass, and
     that one could never authorize, so it ANDed away the `action_type(:read)`
     policy and denied self-reads for anyone not caught by a bypass. On Free
     tier that is every user — the super-admin bypass is PRO-gated.
  2. Hidden behind it, `SharesTenantWithActor` generated invalid SQL
     (`= ANY((SELECT ...)::uuid[])`, which Postgres cannot cast). The blanket
     forbid short-circuited before the filter ever ran, so it never surfaced.

  These tests pin the fixed behaviour and the Free-tier access rules around it.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers,
    only: [create_user: 1, create_tenant: 1, create_membership: 3]

  alias AlterneraProxy.Accounts.User

  # Ash wraps a filtered-out read as Invalid<NotFound> and an outright policy
  # denial as Forbidden. Both mean "denied"; assert on that property.
  defp assert_denied({:error, %Ash.Error.Forbidden{}}), do: :ok

  defp assert_denied({:error, %Ash.Error.Invalid{errors: errors}}) do
    assert Enum.any?(errors, &match?(%Ash.Error.Query.NotFound{}, &1)),
           "expected a NotFound among #{inspect(errors)}"
  end

  defp assert_denied(other),
    do: flunk("expected the request to be denied, got: #{inspect(other)}")

  # Mirrors how the admin UI creates users (admin/users_tab.ex) — the default
  # :create action accepts no inputs and is not a path anything actually uses.
  defp register_another_user(actor) do
    User
    |> Ash.Changeset.for_create(:register_with_password, %{
      email: "created#{System.unique_integer([:positive])}@test.com",
      password: "password123",
      password_confirmation: "password123"
    })
    |> Ash.create(actor: actor)
  end

  # Scoped to this test process rather than the global app env, so the module
  # can stay async. Dies with the test process.
  defp set_features(features) do
    AlterneraProxy.Licensing.put_test_override(:features, features)
  end

  describe "Free tier (super-admin bypass disabled)" do
    setup do
      set_features(%{super_admin_bypass: false, multi_user: false})
      :ok
    end

    test "an ordinary user can read their own record" do
      user = create_user(%{})

      assert {:ok, loaded} = Ash.get(User, user.id, actor: user)
      assert loaded.id == user.id
    end

    test "the default admin can read itself without the PRO bypass" do
      # Succeeds only via the ordinary action_type(:read) self policy — exactly
      # the path the blanket forbid used to kill.
      admin = create_user(%{is_super_admin: true})

      assert {:ok, loaded} = Ash.get(User, admin.id, actor: admin)
      assert loaded.id == admin.id
    end

    test "the default admin can change its own password" do
      # The end-to-end behaviour the bug broke: the security tab reads the user
      # first, then submits this action.
      admin = create_user(%{is_super_admin: true, password: "password123"})

      assert {:ok, _updated} =
               admin
               |> Ash.Changeset.for_update(
                 :change_password,
                 %{
                   current_password: "password123",
                   password: "newpassword456",
                   password_confirmation: "newpassword456"
                 },
                 actor: admin
               )
               |> Ash.update()
    end

    test "even a super admin cannot create new users" do
      # Free tier is a single-user installation. Creation is denied because the
      # super-admin bypass is PRO-gated and no other policy authorizes creates,
      # so Ash's default deny applies.
      admin = create_user(%{is_super_admin: true})

      admin |> register_another_user() |> assert_denied()
    end

    test "an ordinary user cannot create users" do
      user = create_user(%{})

      user |> register_another_user() |> assert_denied()
    end

    test "a user cannot read an unrelated user who shares no tenant" do
      user = create_user(%{})
      stranger = create_user(%{})

      User |> Ash.get(stranger.id, actor: user) |> assert_denied()
    end

    test "a user cannot destroy another user" do
      user = create_user(%{})
      victim = create_user(%{})

      victim |> Ash.destroy(actor: user) |> assert_denied()
    end

    test "an unauthenticated request cannot read users" do
      user = create_user(%{})

      User |> Ash.get(user.id, actor: nil) |> assert_denied()
    end
  end

  describe "SharesTenantWithActor filter" do
    # This check had never executed before the fixes above — the blanket forbid
    # short-circuited ahead of it, which is how invalid SQL survived in it. So
    # assert it actually discriminates, not merely that it runs.
    setup do
      set_features(%{super_admin_bypass: false, multi_user: false})

      tenant = create_tenant(%{})
      member = create_user(%{})
      create_membership(member, tenant, "log_viewer")

      %{tenant: tenant, member: member}
    end

    test "a tenant_admin can read a user in the same tenant", ctx do
      admin = create_user(%{})
      create_membership(admin, ctx.tenant, "tenant_admin")

      assert {:ok, loaded} = Ash.get(User, ctx.member.id, actor: admin)
      assert loaded.id == ctx.member.id
    end

    test "a non-admin member cannot read another user in the same tenant", ctx do
      peer = create_user(%{})
      create_membership(peer, ctx.tenant, "log_viewer")

      User |> Ash.get(ctx.member.id, actor: peer) |> assert_denied()
    end

    test "a tenant_admin whose membership is disabled cannot read the user", ctx do
      admin = create_user(%{})
      membership = create_membership(admin, ctx.tenant, "tenant_admin")
      Ash.update!(membership, %{disabled: true}, authorize?: false, tenant: ctx.tenant.id)

      User |> Ash.get(ctx.member.id, actor: admin) |> assert_denied()
    end

    test "a tenant_admin can read a user whose own membership is disabled", ctx do
      admin = create_user(%{})
      create_membership(admin, ctx.tenant, "tenant_admin")
      disabled = create_user(%{})
      membership = create_membership(disabled, ctx.tenant, "log_viewer")
      Ash.update!(membership, %{disabled: true}, authorize?: false, tenant: ctx.tenant.id)

      assert {:ok, _loaded} = Ash.get(User, disabled.id, actor: admin)
    end

    test "a tenant_admin of a different tenant cannot read the user", ctx do
      other_tenant = create_tenant(%{})
      outsider = create_user(%{})
      create_membership(outsider, other_tenant, "tenant_admin")

      User |> Ash.get(ctx.member.id, actor: outsider) |> assert_denied()
    end
  end

  describe "PRO tier" do
    setup do
      set_features(%{super_admin_bypass: true, multi_user: true})
      :ok
    end

    test "a super admin can create users" do
      # Confirms the Free-tier restriction above is the licensing gate doing its
      # job, not a blanket block that would break PRO too.
      admin = create_user(%{is_super_admin: true})

      assert {:ok, created} = register_another_user(admin)
      assert created.id
    end

    test "an ordinary user still cannot create users" do
      user = create_user(%{})

      user |> register_another_user() |> assert_denied()
    end
  end

  describe ":multi_user gate" do
    test "creation is denied when multi_user is off, even for a super admin" do
      # The explicit gate, isolated from the super-admin bypass.
      set_features(%{super_admin_bypass: false, multi_user: false})
      admin = create_user(%{is_super_admin: true})

      admin |> register_another_user() |> assert_denied()
    end

    test "the super-admin bypass overrides the multi_user gate" do
      # Documents a real limitation rather than pretending it away: Ash bypasses
      # short-circuit before ordinary policies, so a PRO installation that
      # explicitly sets multi_user: false while leaving super_admin_bypass on
      # still lets super admins create users. This combination cannot arise from
      # tier alone — both features fall back to pro?() — only from a hand-written
      # per-feature override. If that ever needs to hold, the fix is to narrow
      # the super-admin bypass to exclude :create, not to change this policy.
      set_features(%{super_admin_bypass: true, multi_user: false})
      admin = create_user(%{is_super_admin: true})

      assert {:ok, _created} = register_another_user(admin)
    end
  end
end
