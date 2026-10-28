defmodule AlterneraProxy.Accounts.UserTenantMembershipViewUnmaskedTest do
  @moduledoc """
  Setting a membership's `view_unmasked` to `true` requires the licensed
  `:masking_access` feature AND that the writer may already see the
  tenant's data unmasked themselves (`AlterneraProxy.MaskingAccess`) — the
  writer cannot grant more than they hold. Clearing it back to `false` is
  always allowed.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.UserTenantMembership
  alias AlterneraProxy.Licensing

  setup do
    tenant = create_tenant()
    admin = create_user(%{})
    create_membership(admin, tenant, "tenant_admin")

    viewer = create_user(%{})
    viewer_membership = create_membership(viewer, tenant, "log_viewer")

    %{tenant: tenant, admin: admin, viewer: viewer, viewer_membership: viewer_membership}
  end

  describe "create" do
    test "a tenant admin may grant the flag once licensed", ctx do
      Licensing.put_test_override(:features, %{masking_access: true})
      user = create_user(%{})

      {:ok, membership} =
        UserTenantMembership
        |> Ash.Changeset.for_create(
          :create,
          %{
            user_id: user.id,
            tenant_id: ctx.tenant.id,
            role: "log_viewer",
            view_unmasked: true
          },
          actor: ctx.admin,
          authorize?: false
        )
        |> Ash.create()

      assert membership.view_unmasked
    end

    test "refused without the license", ctx do
      Licensing.put_test_override(:features, %{masking_access: false})
      user = create_user(%{})

      assert {:error, error} =
               UserTenantMembership
               |> Ash.Changeset.for_create(
                 :create,
                 %{
                   user_id: user.id,
                   tenant_id: ctx.tenant.id,
                   role: "log_viewer",
                   view_unmasked: true
                 },
                 actor: ctx.admin,
                 authorize?: false
               )
               |> Ash.create()

      assert Exception.message(error) =~ "view_unmasked: requires a license"
    end

    test "refused for a writer who may not see the tenant unmasked", ctx do
      Licensing.put_test_override(:features, %{masking_access: true})
      user = create_user(%{})

      assert {:error, error} =
               UserTenantMembership
               |> Ash.Changeset.for_create(
                 :create,
                 %{
                   user_id: user.id,
                   tenant_id: ctx.tenant.id,
                   role: "log_viewer",
                   view_unmasked: true
                 },
                 actor: ctx.viewer,
                 authorize?: false
               )
               |> Ash.create()

      assert Exception.message(error) =~ "view_unmasked"
    end

    test "false is always accepted, license or not", ctx do
      Licensing.put_test_override(:features, %{masking_access: false})
      user = create_user(%{})

      assert {:ok, membership} =
               UserTenantMembership
               |> Ash.Changeset.for_create(
                 :create,
                 %{
                   user_id: user.id,
                   tenant_id: ctx.tenant.id,
                   role: "log_viewer",
                   view_unmasked: false
                 },
                 actor: ctx.viewer,
                 authorize?: false
               )
               |> Ash.create()

      refute membership.view_unmasked
    end

    test "the system actor may seed the flag directly", ctx do
      Licensing.put_test_override(:features, %{masking_access: false})
      user = create_user(%{})

      assert {:ok, membership} =
               UserTenantMembership
               |> Ash.Changeset.for_create(
                 :create,
                 %{
                   user_id: user.id,
                   tenant_id: ctx.tenant.id,
                   role: "log_viewer",
                   view_unmasked: true
                 },
                 actor: AlterneraProxy.SystemActor.new()
               )
               |> Ash.create()

      assert membership.view_unmasked
    end
  end

  describe "update" do
    test "a tenant admin may grant the flag once licensed", ctx do
      Licensing.put_test_override(:features, %{masking_access: true})

      {:ok, updated} =
        ctx.viewer_membership
        |> Ash.Changeset.for_update(:update, %{view_unmasked: true},
          actor: ctx.admin,
          authorize?: false
        )
        |> Ash.update()

      assert updated.view_unmasked
    end

    test "refused without the license", ctx do
      Licensing.put_test_override(:features, %{masking_access: false})

      assert {:error, error} =
               ctx.viewer_membership
               |> Ash.Changeset.for_update(:update, %{view_unmasked: true},
                 actor: ctx.admin,
                 authorize?: false
               )
               |> Ash.update()

      assert Exception.message(error) =~ "view_unmasked: requires a license"
    end

    test "clearing the flag stays possible after a license lapse", ctx do
      Licensing.put_test_override(:features, %{masking_access: true})

      {:ok, flagged} =
        ctx.viewer_membership
        |> Ash.Changeset.for_update(:update, %{view_unmasked: true},
          actor: ctx.admin,
          authorize?: false
        )
        |> Ash.update()

      Licensing.put_test_override(:features, %{masking_access: false})

      {:ok, cleared} =
        flagged
        |> Ash.Changeset.for_update(:update, %{view_unmasked: false},
          actor: ctx.admin,
          authorize?: false
        )
        |> Ash.update()

      refute cleared.view_unmasked
    end

    test "an unrelated update (role unchanged) is not re-gated", ctx do
      Licensing.put_test_override(:features, %{masking_access: true})

      {:ok, flagged} =
        ctx.viewer_membership
        |> Ash.Changeset.for_update(:update, %{view_unmasked: true},
          actor: ctx.admin,
          authorize?: false
        )
        |> Ash.update()

      Licensing.put_test_override(:features, %{masking_access: false})

      assert {:ok, updated} =
               flagged
               |> Ash.Changeset.for_update(:update, %{disabled: false},
                 actor: ctx.admin,
                 authorize?: false
               )
               |> Ash.update()

      assert updated.view_unmasked
    end
  end
end
