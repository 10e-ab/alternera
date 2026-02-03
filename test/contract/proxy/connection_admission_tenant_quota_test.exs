defmodule ReactiveProxy.Proxy.ConnectionAdmissionTenantQuotaTest do
  use ReactiveProxy.DataCase, async: false

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Proxy.ConnectionAdmission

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

    ReactiveProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    # Create a tenant without quota (unlimited)
    {:ok, unlimited_tenant} =
      Tenant.create(
        %{
          name: "Unlimited Tenant #{System.unique_integer([:positive])}",
          max_concurrent_connections: nil
        },
        authorize?: false
      )

    ReactiveProxy.SettingsCache.update_tenant_settings_sync(unlimited_tenant.id, unlimited_tenant)

    on_exit(fn ->
      # Clean up connection counts after each test
      ConnectionAdmission.reset_tenant_connection_count(tenant.id)
      ConnectionAdmission.reset_tenant_connection_count(unlimited_tenant.id)
    end)

    %{tenant: tenant, unlimited_tenant: unlimited_tenant}
  end

  describe "claim_tenant_slot/1" do
    test "allows connection within quota", %{tenant: tenant} do
      assert :ok = ConnectionAdmission.claim_tenant_slot(tenant.id)
      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 1
    end

    test "allows multiple connections within quota", %{tenant: tenant} do
      for _ <- 1..5 do
        assert :ok = ConnectionAdmission.claim_tenant_slot(tenant.id)
      end

      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 5
    end

    test "rejects connection when quota exceeded", %{tenant: tenant} do
      # Fill up quota
      for _ <- 1..5 do
        :ok = ConnectionAdmission.claim_tenant_slot(tenant.id)
      end

      # Next should be rejected
      assert {:error, :tenant_quota_exceeded} = ConnectionAdmission.claim_tenant_slot(tenant.id)

      # Count should still be 5 (not incremented for rejected connection)
      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 5
    end

    test "allows unlimited connections for tenant without quota", %{unlimited_tenant: tenant} do
      # Claim many slots
      for _ <- 1..100 do
        assert :ok = ConnectionAdmission.claim_tenant_slot(tenant.id)
      end

      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 100
    end

    test "handles nil tenant_id", %{} do
      # Should allow nil tenant
      assert :ok = ConnectionAdmission.claim_tenant_slot(nil)
    end
  end

  describe "release_tenant_slot/1" do
    test "decrements connection count", %{tenant: tenant} do
      # Claim some slots
      :ok = ConnectionAdmission.claim_tenant_slot(tenant.id)
      :ok = ConnectionAdmission.claim_tenant_slot(tenant.id)
      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 2

      # Release one
      :ok = ConnectionAdmission.release_tenant_slot(tenant.id)
      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 1
    end

    test "does not go below zero", %{tenant: tenant} do
      # Release without claiming
      :ok = ConnectionAdmission.release_tenant_slot(tenant.id)
      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 0

      # Multiple releases should still be 0
      :ok = ConnectionAdmission.release_tenant_slot(tenant.id)
      :ok = ConnectionAdmission.release_tenant_slot(tenant.id)
      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 0
    end

    test "allows new connection after release frees up quota", %{tenant: tenant} do
      # Fill quota
      for _ <- 1..5 do
        :ok = ConnectionAdmission.claim_tenant_slot(tenant.id)
      end

      # Should be at quota
      assert {:error, :tenant_quota_exceeded} = ConnectionAdmission.claim_tenant_slot(tenant.id)

      # Release one
      :ok = ConnectionAdmission.release_tenant_slot(tenant.id)

      # Should be able to claim again
      assert :ok = ConnectionAdmission.claim_tenant_slot(tenant.id)
    end

    test "handles nil tenant_id", %{} do
      assert :ok = ConnectionAdmission.release_tenant_slot(nil)
    end
  end

  describe "get_tenant_connection_count/1" do
    test "returns 0 for tenant with no connections", %{tenant: tenant} do
      ConnectionAdmission.reset_tenant_connection_count(tenant.id)
      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 0
    end

    test "returns current count", %{tenant: tenant} do
      :ok = ConnectionAdmission.claim_tenant_slot(tenant.id)
      :ok = ConnectionAdmission.claim_tenant_slot(tenant.id)
      :ok = ConnectionAdmission.claim_tenant_slot(tenant.id)

      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 3
    end

    test "returns 0 for nil tenant_id" do
      assert ConnectionAdmission.get_tenant_connection_count(nil) == 0
    end
  end

  describe "reset_tenant_connection_count/1" do
    test "resets count to zero", %{tenant: tenant} do
      # Claim some slots
      for _ <- 1..3 do
        :ok = ConnectionAdmission.claim_tenant_slot(tenant.id)
      end

      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 3

      # Reset
      :ok = ConnectionAdmission.reset_tenant_connection_count(tenant.id)
      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 0
    end

    test "does not affect other tenants", %{tenant: tenant, unlimited_tenant: other_tenant} do
      :ok = ConnectionAdmission.claim_tenant_slot(tenant.id)
      :ok = ConnectionAdmission.claim_tenant_slot(other_tenant.id)

      :ok = ConnectionAdmission.reset_tenant_connection_count(tenant.id)

      assert ConnectionAdmission.get_tenant_connection_count(tenant.id) == 0
      assert ConnectionAdmission.get_tenant_connection_count(other_tenant.id) == 1
    end
  end

  describe "tenant_connection_stats/1" do
    test "returns stats for tenant with quota", %{tenant: tenant} do
      :ok = ConnectionAdmission.claim_tenant_slot(tenant.id)
      :ok = ConnectionAdmission.claim_tenant_slot(tenant.id)

      stats = ConnectionAdmission.tenant_connection_stats(tenant.id)

      assert stats.tenant_id == tenant.id
      assert stats.current_connections == 2
      assert stats.max_connections == 5
      assert stats.quota_unlimited == false
    end

    test "returns stats for tenant without quota", %{unlimited_tenant: tenant} do
      :ok = ConnectionAdmission.claim_tenant_slot(tenant.id)

      stats = ConnectionAdmission.tenant_connection_stats(tenant.id)

      assert stats.tenant_id == tenant.id
      assert stats.current_connections == 1
      assert stats.max_connections == nil
      assert stats.quota_unlimited == true
    end
  end
end
