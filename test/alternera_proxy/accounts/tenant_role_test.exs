defmodule AlterneraProxy.Accounts.TenantRoleTest do
  @moduledoc """
  `TenantRole` keeps "not an admin" and "could not find out" apart — the
  latter used to be answered as a permissions denial by every LiveView that
  asked. A disabled membership must never count as admin.
  """
  # async: false — the module-level Logger override below is process-global.
  use AlterneraProxy.DataCase, async: false

  import ExUnit.CaptureLog

  import AlterneraProxy.TestHelpers,
    only: [create_user: 1, create_tenant: 1, create_membership: 3]

  alias AlterneraProxy.Accounts.TenantRole

  setup do
    # The test env mutes logging (`level: :none`); enable errors for this one
    # module so the read-failure log line can be asserted with capture_log.
    Logger.put_module_level(TenantRole, :error)
    on_exit(fn -> Logger.delete_module_level(TenantRole) end)

    tenant = create_tenant(%{})
    user = create_user(%{})
    %{tenant: tenant, user: user}
  end

  describe "tenant_admin/2" do
    test "enabled tenant_admin membership is {:ok, true}", %{tenant: tenant, user: user} do
      create_membership(user, tenant, "tenant_admin")
      assert {:ok, true} = TenantRole.tenant_admin(user, tenant.id)
    end

    test "other roles are {:ok, false}", %{tenant: tenant, user: user} do
      create_membership(user, tenant, "log_viewer")
      assert {:ok, false} = TenantRole.tenant_admin(user, tenant.id)
    end

    test "no membership at all is {:ok, false}, not an error", %{tenant: tenant, user: user} do
      assert {:ok, false} = TenantRole.tenant_admin(user, tenant.id)
    end

    test "a disabled tenant_admin membership is {:ok, false}", %{tenant: tenant, user: user} do
      membership = create_membership(user, tenant, "tenant_admin")

      membership
      |> Ash.Changeset.for_update(:update, %{disabled: true})
      |> Ash.update!(authorize?: false)

      assert {:ok, false} = TenantRole.tenant_admin(user, tenant.id)
    end

    test "a failed read is {:error, reason} and is logged", %{tenant: tenant, user: user} do
      # A tenant id the uuid argument cannot cast makes the read itself fail
      # before any row is consulted — the same shape a dropped checkout takes.
      log =
        capture_log(fn ->
          assert {:error, %Ash.Error.Invalid{}} = TenantRole.tenant_admin(user, "not-a-uuid")
        end)

      assert log =~ "Could not read tenant membership for user #{user.id}"
      # The same user is still answered normally for a readable tenant.
      assert {:ok, false} = TenantRole.tenant_admin(user, tenant.id)
    end
  end

  describe "tenant_admin?/2" do
    test "fails closed on a read error", %{user: user} do
      capture_log(fn ->
        refute TenantRole.tenant_admin?(user, "not-a-uuid")
      end)
    end

    test "answers the membership row", %{tenant: tenant, user: user} do
      refute TenantRole.tenant_admin?(user, tenant.id)
      create_membership(user, tenant, "tenant_admin")
      assert TenantRole.tenant_admin?(user, tenant.id)
    end
  end
end
