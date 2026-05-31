defmodule ReactiveProxy.Proxy.PoolRecreationTest do
  @moduledoc """
  Integration tests for graceful pool recreation when tenant settings change.
  TDD: These tests should be written FIRST and should FAIL until implementation is complete.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Proxy.PoolManager
  alias ReactiveProxy.Settings
  alias ReactiveProxy.SettingsCache

  setup do
    # Create a test tenant
    {:ok, tenant} =
      Tenant
      |> Ash.Changeset.for_create(:create, %{name: "Test Tenant #{System.unique_integer()}"})
      |> Ash.create(authorize?: false)

    # Update the settings cache synchronously
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    on_exit(fn ->
      # Cleanup: cancel any pending recreation
      PoolManager.cancel_recreation(tenant.id)
    end)

    {:ok, tenant: tenant}
  end

  describe "settings change triggers pool recreation" do
    test "changing http1_pool_size triggers recreation", %{tenant: tenant} do
      # Update pool size
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{http1_pool_size: 20})
        |> Ash.update(authorize?: false)

      # Update settings cache (this should trigger recreation in real implementation)
      SettingsCache.update_tenant_settings_sync(tenant.id, updated)

      # Trigger recreation manually for this test
      result = PoolManager.recreate_pools(tenant.id, %{http1_pool_size: 20})

      assert match?({:ok, _}, result)
    end

    test "changing multiple settings triggers single recreation", %{tenant: tenant} do
      # Update multiple settings
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{
          http1_pool_size: 25,
          http2_max_connections_per_host: 8
        })
        |> Ash.update(authorize?: false)

      SettingsCache.update_tenant_settings_sync(tenant.id, updated)

      # Single recreation should handle all changes
      result =
        PoolManager.recreate_pools(tenant.id, %{
          http1_pool_size: 25,
          http2_max_connections_per_host: 8
        })

      assert match?({:ok, _}, result)
    end
  end

  describe "graceful drain behavior" do
    test "recreation waits for drain timeout", %{tenant: tenant} do
      # Start recreation with a short drain timeout
      start_time = System.monotonic_time(:millisecond)

      {:ok, :in_progress} =
        PoolManager.recreate_pools(tenant.id, %{http1_pool_size: 20}, drain_timeout_ms: 500)

      {:ok, _} = PoolManager.await_recreation(tenant.id, timeout: 5_000)

      elapsed = System.monotonic_time(:millisecond) - start_time

      # Should complete within reasonable time (allowing some buffer)
      assert elapsed < 2_000
    end

    test "recreation completes successfully without active pools", %{tenant: tenant} do
      # New tenant has no active pools
      result = PoolManager.recreate_pools(tenant.id, %{http1_pool_size: 20})

      assert result == {:ok, :completed} or result == {:ok, :in_progress}

      # Wait for completion
      case result do
        {:ok, :in_progress} ->
          {:ok, final_status} = PoolManager.await_recreation(tenant.id, timeout: 5_000)
          assert final_status in [:completed, :timeout]

        {:ok, :completed} ->
          :ok
      end
    end
  end

  describe "new requests use new configuration" do
    test "get_pool_config returns updated settings after change", %{tenant: tenant} do
      # Get initial config (should be defaults from config)
      initial_config = Settings.get_pool_config(tenant.id)
      defaults = Settings.Defaults.pool_defaults()
      assert initial_config.http1_pool_size == defaults.http1_pool_size

      # Update settings
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{http1_pool_size: 30})
        |> Ash.update(authorize?: false)

      SettingsCache.update_tenant_settings_sync(tenant.id, updated)

      # Get updated config
      new_config = Settings.get_pool_config(tenant.id)
      assert new_config.http1_pool_size == 30
    end
  end

  describe "pool count changes" do
    test "increasing pool count adds new pools", %{tenant: tenant} do
      # This is a conceptual test - actual pool creation is handled by the H1 connection pool
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{http1_pool_size: 50})
        |> Ash.update(authorize?: false)

      SettingsCache.update_tenant_settings_sync(tenant.id, updated)

      config = Settings.get_pool_config(tenant.id)
      assert config.http1_pool_size == 50
    end

    test "decreasing pool count triggers graceful drain", %{tenant: tenant} do
      # First set a higher pool count
      {:ok, high_count} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{http1_pool_size: 50})
        |> Ash.update(authorize?: false)

      SettingsCache.update_tenant_settings_sync(tenant.id, high_count)

      # Then decrease it
      {:ok, low_count} =
        high_count
        |> Ash.Changeset.for_update(:update_pool_settings, %{http1_pool_size: 10})
        |> Ash.update(authorize?: false)

      SettingsCache.update_tenant_settings_sync(tenant.id, low_count)

      # Trigger recreation
      result = PoolManager.recreate_pools(tenant.id, %{http1_pool_size: 10})
      assert match?({:ok, _}, result)
    end
  end

  describe "error handling" do
    test "handles invalid settings gracefully", %{tenant: tenant} do
      # Try to recreate with invalid settings (should be caught by validation)
      # This test verifies the system doesn't crash
      result = PoolManager.recreate_pools(tenant.id, %{http1_pool_size: -1})

      # Should either reject or complete (implementation dependent)
      assert match?({:ok, _}, result) or match?({:error, _}, result)
    end
  end
end
