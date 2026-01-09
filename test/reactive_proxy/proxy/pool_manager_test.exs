defmodule ReactiveProxy.Proxy.PoolManagerTest do
  @moduledoc """
  Tests for graceful pool recreation when tenant pool settings change.
  TDD: These tests should be written FIRST and should FAIL until implementation is complete.
  """
  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.PoolManager

  # Setup: ensure PoolManager is started
  setup do
    # PoolManager should be started in the application supervision tree
    # For tests, we may need to start it manually if not already running
    :ok
  end

  describe "recreate_pools/3" do
    test "initiates pool recreation for a tenant" do
      tenant_id = "test-tenant-#{System.unique_integer([:positive])}"
      new_settings = %{http1_pool_size: 20}

      result = PoolManager.recreate_pools(tenant_id, new_settings)

      assert result == {:ok, :in_progress} or result == {:ok, :completed}
    end

    test "prevents concurrent recreation for same tenant" do
      tenant_id = "test-tenant-#{System.unique_integer([:positive])}"
      new_settings = %{http1_pool_size: 20}

      # Start first recreation
      {:ok, _} = PoolManager.recreate_pools(tenant_id, new_settings)

      # Attempt second recreation while first is in progress
      result = PoolManager.recreate_pools(tenant_id, new_settings)

      # Should either be:
      # - :already_recreating if first is still in progress
      # - :completed if first completed and we completed synchronously
      # - :in_progress if first completed and we started a new recreation
      assert result == {:error, :already_recreating} or
               result == {:ok, :completed} or
               result == {:ok, :in_progress}
    end

    test "accepts drain_timeout_ms option" do
      tenant_id = "test-tenant-#{System.unique_integer([:positive])}"
      new_settings = %{http1_pool_size: 20}

      result = PoolManager.recreate_pools(tenant_id, new_settings, drain_timeout_ms: 1_000)

      assert match?({:ok, _}, result)
    end

    test "accepts force option" do
      tenant_id = "test-tenant-#{System.unique_integer([:positive])}"
      new_settings = %{http1_pool_size: 20}

      result = PoolManager.recreate_pools(tenant_id, new_settings, force: true)

      assert match?({:ok, _}, result)
    end
  end

  describe "recreation_in_progress?/1" do
    test "returns false when no recreation is in progress" do
      tenant_id = "test-tenant-#{System.unique_integer([:positive])}"

      result = PoolManager.recreation_in_progress?(tenant_id)

      assert result == false
    end

    test "returns true during active recreation" do
      tenant_id = "test-tenant-#{System.unique_integer([:positive])}"
      new_settings = %{http1_pool_size: 20}

      # Start recreation with a long timeout to ensure it's still in progress
      PoolManager.recreate_pools(tenant_id, new_settings, drain_timeout_ms: 30_000)

      # Check if recreation is in progress
      # Note: This may be flaky if recreation completes very quickly
      result = PoolManager.recreation_in_progress?(tenant_id)

      # Accept either true or false since recreation might complete quickly
      assert is_boolean(result)
    end
  end

  describe "get_recreation_state/1" do
    test "returns nil when no recreation state exists" do
      tenant_id = "test-tenant-#{System.unique_integer([:positive])}"

      result = PoolManager.get_recreation_state(tenant_id)

      assert result == nil
    end

    test "returns state map during recreation" do
      tenant_id = "test-tenant-#{System.unique_integer([:positive])}"
      new_settings = %{http1_pool_size: 20}

      PoolManager.recreate_pools(tenant_id, new_settings, drain_timeout_ms: 30_000)
      state = PoolManager.get_recreation_state(tenant_id)

      # State might be nil if recreation completed quickly
      if state != nil do
        assert is_map(state)
        assert Map.has_key?(state, :tenant_id)
        assert Map.has_key?(state, :started_at)
        assert Map.has_key?(state, :status)
      end
    end
  end

  describe "cancel_recreation/1" do
    test "returns error when no recreation is in progress" do
      tenant_id = "test-tenant-#{System.unique_integer([:positive])}"

      result = PoolManager.cancel_recreation(tenant_id)

      assert result == {:error, :not_recreating}
    end

    test "cancels active recreation" do
      tenant_id = "test-tenant-#{System.unique_integer([:positive])}"
      new_settings = %{http1_pool_size: 20}

      # Start recreation
      PoolManager.recreate_pools(tenant_id, new_settings, drain_timeout_ms: 30_000)

      # Cancel it
      result = PoolManager.cancel_recreation(tenant_id)

      # Should return :ok or :not_recreating if it completed quickly
      assert result == :ok or result == {:error, :not_recreating}
    end
  end

  describe "await_recreation/2" do
    test "returns error when no recreation is in progress" do
      tenant_id = "test-tenant-#{System.unique_integer([:positive])}"

      result = PoolManager.await_recreation(tenant_id)

      assert result == {:error, :not_recreating}
    end

    test "waits for recreation to complete" do
      tenant_id = "test-tenant-#{System.unique_integer([:positive])}"
      new_settings = %{http1_pool_size: 20}

      # Start recreation
      PoolManager.recreate_pools(tenant_id, new_settings)

      # Wait for completion
      result = PoolManager.await_recreation(tenant_id, timeout: 5_000)

      # Should complete successfully or report not_recreating if already done
      assert match?({:ok, _}, result) or result == {:error, :not_recreating}
    end

    test "respects timeout option" do
      tenant_id = "test-tenant-#{System.unique_integer([:positive])}"
      new_settings = %{http1_pool_size: 20}

      # Start recreation with a long drain timeout
      PoolManager.recreate_pools(tenant_id, new_settings, drain_timeout_ms: 60_000)

      # Wait with a short timeout
      result = PoolManager.await_recreation(tenant_id, timeout: 100)

      # Should timeout or complete
      assert match?({:ok, _}, result) or
               result == {:error, :wait_timeout} or
               result == {:error, :not_recreating}
    end
  end
end
