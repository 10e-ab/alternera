defmodule AlterneraProxy.MaskingAccessTest do
  @moduledoc """
  `AlterneraProxy.MaskingAccess.unmasked?/2`, extended for `view_unmasked`:
  the USER side (`user_permits_unmasked?/2`) and the KEY side (when the
  actor has one) must BOTH permit it. The licensed `:masking_access`
  feature gates only the flag-based path on either side; the role-based
  path (a licensed super admin, or an enabled `tenant_admin` membership /
  key) is unaffected and always available.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.MaskingAccess

  setup do
    tenant = create_tenant()
    admin = create_user(%{})
    create_membership(admin, tenant, "tenant_admin")

    viewer = create_user(%{})
    viewer_membership = create_membership(viewer, tenant, "log_viewer")

    %{tenant: tenant, admin: admin, viewer: viewer, viewer_membership: viewer_membership}
  end

  # Seeded as the system actor so the grant itself isn't gated by the
  # validation under test elsewhere (UserTenantMembershipViewUnmaskedTest).
  defp grant_flag!(membership) do
    membership
    |> Ash.Changeset.for_update(:update, %{view_unmasked: true},
      actor: AlterneraProxy.SystemActor.new()
    )
    |> Ash.update!()
  end

  defp fake_key(user, role, view_unmasked \\ false) do
    %{
      user
      | __metadata__:
          Map.put(user.__metadata__ || %{}, :api_key, %{
            role: role,
            view_unmasked: view_unmasked
          })
    }
  end

  describe "role-based access (unaffected by the feature)" do
    test "a tenant admin sees unmasked data", ctx do
      assert MaskingAccess.unmasked?(ctx.admin, ctx.tenant.id)
    end

    test "a log viewer stays masked", ctx do
      refute MaskingAccess.unmasked?(ctx.viewer, ctx.tenant.id)
    end

    test "no actor, no tenant, and the system actor all stay masked", ctx do
      refute MaskingAccess.unmasked?(nil, ctx.tenant.id)
      refute MaskingAccess.unmasked?(ctx.admin, nil)
      refute MaskingAccess.unmasked?(AlterneraProxy.SystemActor.new(), ctx.tenant.id)
    end

    test "a disabled tenant-admin membership stays masked", ctx do
      user = create_user(%{})
      membership = create_membership(user, ctx.tenant, "tenant_admin")

      membership
      |> Ash.Changeset.for_update(:update, %{disabled: true},
        actor: AlterneraProxy.SystemActor.new()
      )
      |> Ash.update!()

      refute MaskingAccess.unmasked?(user, ctx.tenant.id)
    end
  end

  describe "the view_unmasked flag" do
    test "ignored while :masking_access is off, even when stored true", ctx do
      Licensing.put_test_override(:features, %{masking_access: false})
      grant_flag!(ctx.viewer_membership)

      refute MaskingAccess.unmasked?(ctx.viewer, ctx.tenant.id)
    end

    test "a log_viewer membership with the flag reads unmasked once licensed", ctx do
      Licensing.put_test_override(:features, %{masking_access: true})
      grant_flag!(ctx.viewer_membership)

      assert MaskingAccess.unmasked?(ctx.viewer, ctx.tenant.id)
    end

    test "a log_viewer KEY owned by a tenant_admin reads unmasked", ctx do
      Licensing.put_test_override(:features, %{masking_access: true})
      actor = fake_key(ctx.admin, :log_viewer, true)

      assert MaskingAccess.unmasked?(actor, ctx.tenant.id)
    end

    test "a tenant_admin KEY owned by a log_viewer-with-flag reads unmasked", ctx do
      Licensing.put_test_override(:features, %{masking_access: true})
      grant_flag!(ctx.viewer_membership)
      actor = fake_key(ctx.viewer, :tenant_admin)

      assert MaskingAccess.unmasked?(actor, ctx.tenant.id)
    end

    test "a key with the flag whose owner lost the flag reads masked", ctx do
      Licensing.put_test_override(:features, %{masking_access: true})
      flagged = grant_flag!(ctx.viewer_membership)
      actor = fake_key(ctx.viewer, :log_viewer, true)
      assert MaskingAccess.unmasked?(actor, ctx.tenant.id)

      flagged
      |> Ash.Changeset.for_update(:update, %{view_unmasked: false},
        actor: AlterneraProxy.SystemActor.new()
      )
      |> Ash.update!()

      refute MaskingAccess.unmasked?(actor, ctx.tenant.id)
    end

    test "a key without the flag, owned by a flagged member, stays masked", ctx do
      Licensing.put_test_override(:features, %{masking_access: true})
      grant_flag!(ctx.viewer_membership)
      actor = fake_key(ctx.viewer, :log_viewer, false)

      refute MaskingAccess.unmasked?(actor, ctx.tenant.id)
    end

    test "user_permits_unmasked?/2 ignores the actor's own key", ctx do
      Licensing.put_test_override(:features, %{masking_access: true})
      grant_flag!(ctx.viewer_membership)
      # A tenant_admin key on a flagged log_viewer: the user side alone
      # still reports true via the flag, independent of the key in hand.
      actor = fake_key(ctx.viewer, :tenant_admin)

      assert MaskingAccess.user_permits_unmasked?(actor, ctx.tenant.id)
    end
  end
end
