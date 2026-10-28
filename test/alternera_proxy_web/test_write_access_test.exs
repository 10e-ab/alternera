defmodule AlterneraProxyWeb.TestWriteAccessTest do
  @moduledoc """
  `TestWriteAccess` answers whether a signed-in user may create tests in a
  tenant: a tenant admin, a test admin or the licensed super admin may, and
  nobody else. A membership that could not be read is `:unknown`, which is
  not the same answer as `:denied`.
  """
  # async: false — the module-level Logger override below is process-global.
  use AlterneraProxy.DataCase, async: false

  import ExUnit.CaptureLog

  import AlterneraProxy.TestHelpers,
    only: [create_user: 1, create_tenant: 1, create_membership: 3]

  alias AlterneraProxy.Accounts.EffectiveRole
  alias AlterneraProxyWeb.TestWriteAccess

  setup do
    # The test env mutes logging (`level: :none`).
    for {module, level} <- [{TestWriteAccess, :warning}, {EffectiveRole, :error}] do
      Logger.put_module_level(module, level)
      on_exit(fn -> Logger.delete_module_level(module) end)
    end

    %{tenant: create_tenant(%{}), user: create_user(%{})}
  end

  defp disable(membership, tenant) do
    membership
    |> Ash.Changeset.for_update(:update, %{disabled: true})
    |> Ash.update!(authorize?: false, tenant: tenant.id)
  end

  describe "check/2" do
    for role <- ["tenant_admin", "test_admin"] do
      test "grants a #{role}", %{tenant: tenant, user: user} do
        create_membership(user, tenant, unquote(role))
        assert TestWriteAccess.check(user, tenant.id) == :granted
      end

      test "denies a #{role} whose membership is disabled", %{tenant: tenant, user: user} do
        user |> create_membership(tenant, unquote(role)) |> disable(tenant)
        assert TestWriteAccess.check(user, tenant.id) == :denied
      end
    end

    test "denies a log_viewer", %{tenant: tenant, user: user} do
      create_membership(user, tenant, "log_viewer")
      assert TestWriteAccess.check(user, tenant.id) == :denied
    end

    test "denies a user with no membership in the tenant", %{tenant: tenant, user: user} do
      create_membership(user, create_tenant(%{}), "tenant_admin")
      assert TestWriteAccess.check(user, tenant.id) == :denied
    end

    test "denies without a user or without a tenant", %{tenant: tenant, user: user} do
      assert TestWriteAccess.check(nil, tenant.id) == :denied
      assert TestWriteAccess.check(user, nil) == :denied
      assert TestWriteAccess.check(nil, nil) == :denied
    end

    test "grants the licensed super admin without a membership", %{tenant: tenant} do
      # config/test.exs turns the super_admin_bypass gate on.
      admin = create_user(%{is_super_admin: true})
      assert TestWriteAccess.check(admin, tenant.id) == :granted
    end

    test "holds a super admin to their membership without the licence", %{tenant: tenant} do
      AlterneraProxy.Licensing.put_test_override(:pro, false)
      AlterneraProxy.Licensing.put_test_override(:features, %{super_admin_bypass: false})

      admin = create_user(%{is_super_admin: true})
      assert TestWriteAccess.check(admin, tenant.id) == :denied

      create_membership(admin, tenant, "test_admin")
      assert TestWriteAccess.check(admin, tenant.id) == :granted
    end

    test "is :unknown when the membership cannot be read, and that is logged", %{user: user} do
      # A tenant id the uuid argument cannot cast makes the read itself fail
      # before any row is consulted, the shape a dropped checkout takes.
      log =
        capture_log(fn ->
          assert TestWriteAccess.check(user, "not-a-uuid") == :unknown
        end)

      assert log =~ "Could not read the membership of user #{user.id}"
    end
  end

  describe "granted?/1" do
    test "is true for :granted only" do
      assert TestWriteAccess.granted?(:granted)
      refute TestWriteAccess.granted?(:denied)
      refute TestWriteAccess.granted?(:unknown)
    end
  end

  describe "refusal_message/2" do
    test "tells a denied user what they may not do" do
      assert TestWriteAccess.refusal_message(:denied, "create tests") ==
               "You don't have permission to create tests"
    end

    test "does not claim a denial when the role was never read" do
      assert TestWriteAccess.refusal_message(:unknown, "create tests") ==
               "Your permissions could not be checked. Please try again."
    end
  end

  describe "log_refusal/4" do
    test "names the source, the user, the tenant and the reason", %{tenant: tenant, user: user} do
      denied =
        capture_log(fn ->
          TestWriteAccess.log_refusal("TestsLive save_test", user, tenant.id, :denied)
        end)

      assert denied =~ "TestsLive save_test refused for user \"#{user.id}\""
      assert denied =~ tenant.id
      assert denied =~ "neither a tenant admin nor a test admin"

      unknown =
        capture_log(fn ->
          TestWriteAccess.log_refusal("TestsLive save_test", nil, tenant.id, :unknown)
        end)

      assert unknown =~ "refused for user nil"
      assert unknown =~ "could not be determined"
    end
  end
end
