defmodule AlterneraProxy.Proxy.ConnectionAdmissionTenantQuotaTest do
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Proxy.ConnectionAdmission

  setup do
    # Create a tenant with a connection quota
    {:ok, tenant} =
      Tenant.create(
        %{
          name: "Quota Test Tenant #{System.unique_integer([:positive])}",
          max_concurrent_connections: 5
        },
        authorize?: false
      )

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    # Create a tenant without quota (unlimited)
    {:ok, unlimited_tenant} =
      Tenant.create(
        %{
          name: "Unlimited Tenant #{System.unique_integer([:positive])}",
          max_concurrent_connections: nil
        },
        authorize?: false
      )

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(
      unlimited_tenant.id,
      unlimited_tenant
    )

    on_exit(fn ->
      # Clean up connection counts after each test
      ConnectionAdmission.reset_tenant_connection_count(tenant.id)
      ConnectionAdmission.reset_tenant_connection_count(unlimited_tenant.id)
    end)

    %{tenant: tenant, unlimited_tenant: unlimited_tenant}
  end

  # A live process standing in for a distinct connection handler. Slot ownership
  # is keyed by pid, so each simulated connection needs its own pid (the same pid
  # claiming the same tenant twice is intentionally idempotent — keep-alive reuse).
  defp connection_pid do
    pid = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  describe "claim_tenant_slot/2 — distinct connections" do
    test "allows connection within quota", %{tenant: tenant} do
      assert :ok = ConnectionAdmission.claim_tenant_slot(tenant.id, connection_pid())
      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 1
    end

    test "allows multiple distinct connections within quota", %{tenant: tenant} do
      for _ <- 1..5 do
        assert :ok = ConnectionAdmission.claim_tenant_slot(tenant.id, connection_pid())
      end

      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 5
    end

    test "rejects connection when quota exceeded", %{tenant: tenant} do
      # Fill up quota with distinct connections
      for _ <- 1..5 do
        :ok = ConnectionAdmission.claim_tenant_slot(tenant.id, connection_pid())
      end

      # Next distinct connection should be rejected
      assert {:error, :tenant_quota_exceeded} =
               ConnectionAdmission.claim_tenant_slot(tenant.id, connection_pid())

      # Count should still be 5 (not incremented for rejected connection)
      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 5
    end

    test "allows unlimited connections for tenant without quota", %{unlimited_tenant: tenant} do
      for _ <- 1..100 do
        assert :ok = ConnectionAdmission.claim_tenant_slot(tenant.id, connection_pid())
      end

      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 100
    end

    test "handles nil tenant_id", %{} do
      # Should allow nil tenant
      assert :ok = ConnectionAdmission.claim_tenant_slot(nil)
    end
  end

  describe "claim_tenant_slot/2 — keep-alive idempotency" do
    test "same pid claiming the same tenant twice counts once", %{tenant: tenant} do
      pid = connection_pid()

      assert :ok = ConnectionAdmission.claim_tenant_slot(tenant.id, pid)
      assert :ok = ConnectionAdmission.claim_tenant_slot(tenant.id, pid)

      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 1
    end

    test "re-claim is allowed even when the tenant is at quota", %{tenant: tenant} do
      # Fill quota with 5 distinct connections, the last one being `pid`.
      for _ <- 1..4, do: ConnectionAdmission.claim_tenant_slot(tenant.id, connection_pid())
      pid = connection_pid()
      :ok = ConnectionAdmission.claim_tenant_slot(tenant.id, pid)
      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 5

      # A *new* connection is rejected at quota...
      assert {:error, :tenant_quota_exceeded} =
               ConnectionAdmission.claim_tenant_slot(tenant.id, connection_pid())

      # ...but an existing connection re-authenticating (keep-alive) is allowed
      # and does not change the count.
      assert :ok = ConnectionAdmission.claim_tenant_slot(tenant.id, pid)
      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 5
    end
  end

  describe "claim_tenant_slot/2 — keep-alive tenant switch" do
    test "switching tenants on the same connection releases the old slot", %{
      tenant: tenant,
      unlimited_tenant: other_tenant
    } do
      pid = connection_pid()

      :ok = ConnectionAdmission.claim_tenant_slot(tenant.id, pid)
      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 1

      # Same connection re-authenticates as a different tenant.
      :ok = ConnectionAdmission.claim_tenant_slot(other_tenant.id, pid)

      # Old tenant's slot is released, new tenant's slot is held — a connection
      # only ever counts against one tenant at a time.
      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 0
      assert ConnectionAdmission.get_tenant_connection_count(other_tenant.id) == 1
    end

    test "switching back frees the previous tenant's quota", %{tenant: tenant} do
      # Fill quota, then switch one connection away and confirm a slot opens up.
      pids = for _ <- 1..5, do: connection_pid()
      Enum.each(pids, &ConnectionAdmission.claim_tenant_slot(tenant.id, &1))

      assert {:error, :tenant_quota_exceeded} =
               ConnectionAdmission.claim_tenant_slot(tenant.id, connection_pid())

      # One existing connection switches to an unlimited tenant, freeing a slot.
      [switcher | _] = pids
      {:ok, unlimited} = unlimited_tenant_with_count_zero()
      :ok = ConnectionAdmission.claim_tenant_slot(unlimited.id, switcher)

      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 4
      assert :ok = ConnectionAdmission.claim_tenant_slot(tenant.id, connection_pid())
    end
  end

  describe "release_tenant_slot/1" do
    test "decrements connection count", %{tenant: tenant} do
      pid1 = connection_pid()
      pid2 = connection_pid()
      :ok = ConnectionAdmission.claim_tenant_slot(tenant.id, pid1)
      :ok = ConnectionAdmission.claim_tenant_slot(tenant.id, pid2)
      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 2

      # Release one (from pid1's perspective)
      :ok = ConnectionAdmission.release_tenant_slot(tenant.id, pid1)
      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 1
    end

    test "does not go below zero", %{tenant: tenant} do
      # Release without claiming
      :ok = ConnectionAdmission.release_tenant_slot(tenant.id, connection_pid())
      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 0
    end

    test "allows new connection after release frees up quota", %{tenant: tenant} do
      pids = for _ <- 1..5, do: connection_pid()
      Enum.each(pids, &ConnectionAdmission.claim_tenant_slot(tenant.id, &1))

      # Should be at quota
      assert {:error, :tenant_quota_exceeded} =
               ConnectionAdmission.claim_tenant_slot(tenant.id, connection_pid())

      # Release one
      [released | _] = pids
      :ok = ConnectionAdmission.release_tenant_slot(tenant.id, released)

      # Should be able to claim again
      assert :ok = ConnectionAdmission.claim_tenant_slot(tenant.id, connection_pid())
    end

    test "handles nil tenant_id", %{} do
      assert :ok = ConnectionAdmission.release_tenant_slot(nil)
    end
  end

  describe "release_all_tenant_slots/1" do
    test "releases the slot held by a pid without threading the tenant_id", %{tenant: tenant} do
      pid = connection_pid()
      :ok = ConnectionAdmission.claim_tenant_slot(tenant.id, pid)
      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 1

      :ok = ConnectionAdmission.release_all_tenant_slots(pid)
      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 0
    end

    test "is a no-op when the pid holds nothing", %{tenant: tenant} do
      assert :ok = ConnectionAdmission.release_all_tenant_slots(connection_pid())
      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 0
    end

    test "double release does not double-decrement", %{tenant: tenant} do
      other = connection_pid()
      :ok = ConnectionAdmission.claim_tenant_slot(tenant.id, other)
      pid = connection_pid()
      :ok = ConnectionAdmission.claim_tenant_slot(tenant.id, pid)
      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 2

      :ok = ConnectionAdmission.release_all_tenant_slots(pid)
      :ok = ConnectionAdmission.release_all_tenant_slots(pid)

      # Only pid's slot was released; `other` is untouched.
      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 1
    end
  end

  describe "get_tenant_connection_count/1" do
    test "returns 0 for tenant with no connections", %{tenant: tenant} do
      ConnectionAdmission.reset_tenant_connection_count(tenant.id)
      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 0
    end

    test "returns current count", %{tenant: tenant} do
      for _ <- 1..3, do: ConnectionAdmission.claim_tenant_slot(tenant.id, connection_pid())

      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 3
    end

    test "returns 0 for nil tenant_id" do
      assert ConnectionAdmission.get_tenant_connection_count(nil) == 0
    end
  end

  describe "reset_tenant_connection_count/1" do
    test "resets count to zero", %{tenant: tenant} do
      for _ <- 1..3, do: ConnectionAdmission.claim_tenant_slot(tenant.id, connection_pid())

      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 3

      # Reset
      :ok = ConnectionAdmission.reset_tenant_connection_count(tenant.id)
      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 0
    end

    test "does not affect other tenants", %{tenant: tenant, unlimited_tenant: other_tenant} do
      :ok = ConnectionAdmission.claim_tenant_slot(tenant.id, connection_pid())
      :ok = ConnectionAdmission.claim_tenant_slot(other_tenant.id, connection_pid())

      :ok = ConnectionAdmission.reset_tenant_connection_count(tenant.id)

      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 0
      assert ConnectionAdmission.get_tenant_connection_count(other_tenant.id) == 1
    end
  end

  describe "tenant_connection_stats/1" do
    test "returns stats for tenant with quota", %{tenant: tenant} do
      :ok = ConnectionAdmission.claim_tenant_slot(tenant.id, connection_pid())
      :ok = ConnectionAdmission.claim_tenant_slot(tenant.id, connection_pid())

      stats = ConnectionAdmission.tenant_connection_stats(tenant.id)

      assert stats.tenant_id == tenant.id
      assert stats.current_connections == 2
      assert stats.max_connections == 5
      assert stats.quota_unlimited == false
    end

    test "returns stats for tenant without quota", %{unlimited_tenant: tenant} do
      :ok = ConnectionAdmission.claim_tenant_slot(tenant.id, connection_pid())

      stats = ConnectionAdmission.tenant_connection_stats(tenant.id)

      assert stats.tenant_id == tenant.id
      assert stats.current_connections == 1
      assert stats.max_connections == nil
      assert stats.quota_unlimited == true
    end
  end

  # A fresh unlimited tenant scoped to a single test (the shared one may already
  # carry a count from earlier assertions in the same test).
  defp unlimited_tenant_with_count_zero do
    {:ok, t} =
      Tenant.create(
        %{
          name: "Switch Target Tenant #{System.unique_integer([:positive])}",
          max_concurrent_connections: nil
        },
        authorize?: false
      )

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(t.id, t)
    on_exit(fn -> ConnectionAdmission.reset_tenant_connection_count(t.id) end)
    {:ok, t}
  end
end
