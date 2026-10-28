defmodule AlterneraProxy.Accounts.UserTenantMembershipCreatePolicyTest do
  @moduledoc """
  Creating a membership grants a role in a tenant, so it needs a tenant admin
  of that tenant. The policy said only `actor_present()` and left the role
  check to the members tab, which reads the role when the page is opened: an
  admin removed while the page stayed open, or anyone sending the event to a
  page they could open, added themselves back as `tenant_admin`.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.UserTenantMembership
  alias AlterneraProxy.Licensing

  setup do
    Licensing.put_test_override(:pro, true)
    Licensing.put_test_override(:features, %{multi_tenant: true})

    tenant = create_tenant()
    newcomer = create_user(%{})
    %{tenant: tenant, newcomer: newcomer}
  end

  defp add(actor, tenant, user, role) do
    UserTenantMembership.create(%{user_id: user.id, tenant_id: tenant.id, role: role},
      actor: actor
    )
  end

  test "a tenant admin of the tenant may add a member", ctx do
    admin = create_user(%{})
    create_membership(admin, ctx.tenant, "tenant_admin")

    assert {:ok, _} = add(admin, ctx.tenant, ctx.newcomer, :log_viewer)
  end

  test "a user with no membership in the tenant may not add one, not even for themselves",
       ctx do
    assert {:error, %Ash.Error.Forbidden{}} =
             add(ctx.newcomer, ctx.tenant, ctx.newcomer, :tenant_admin)
  end

  test "a member below tenant admin may not add one", ctx do
    viewer = create_user(%{})
    create_membership(viewer, ctx.tenant, "log_viewer")

    assert {:error, %Ash.Error.Forbidden{}} = add(viewer, ctx.tenant, ctx.newcomer, :log_viewer)
  end

  test "a tenant admin whose membership is disabled may not add one", ctx do
    admin = create_user(%{})
    membership = create_membership(admin, ctx.tenant, "tenant_admin")
    Ash.update!(membership, %{disabled: true}, authorize?: false, tenant: ctx.tenant.id)

    assert {:error, %Ash.Error.Forbidden{}} = add(admin, ctx.tenant, ctx.newcomer, :log_viewer)
  end

  # Removing or disabling yourself is refused; demoting yourself was not, and
  # a tenant whose only admin did so had no one left to manage it.
  test "a tenant admin may not demote their own membership", ctx do
    admin = create_user(%{})
    membership = create_membership(admin, ctx.tenant, "tenant_admin")

    assert {:error, %Ash.Error.Invalid{}} =
             UserTenantMembership.update(membership, %{role: :log_viewer},
               actor: admin,
               tenant: ctx.tenant.id
             )

    other = create_user(%{})
    other_membership = create_membership(other, ctx.tenant, "tenant_admin")

    assert {:ok, %{role: :log_viewer}} =
             UserTenantMembership.update(other_membership, %{role: :log_viewer},
               actor: admin,
               tenant: ctx.tenant.id
             )
  end
end
