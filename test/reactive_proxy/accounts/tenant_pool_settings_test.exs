defmodule ReactiveProxy.Accounts.TenantPoolSettingsTest do
  @moduledoc """
  Tests for tenant pool settings persistence via Ash.
  TDD: These tests should be written FIRST and should FAIL until implementation is complete.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Accounts.Tenant

  describe "pool settings attributes" do
    setup do
      # Create a test tenant
      {:ok, tenant} =
        Tenant
        |> Ash.Changeset.for_create(:create, %{name: "Test Tenant #{System.unique_integer()}"})
        |> Ash.create(authorize?: false)

      {:ok, tenant: tenant}
    end

    test "tenant has pool settings attributes", %{tenant: tenant} do
      # All pool settings should exist and be nil by default
      assert Map.has_key?(tenant, :http1_pool_size)
      assert Map.has_key?(tenant, :http1_pool_timeout_ms)
      assert Map.has_key?(tenant, :http1_idle_timeout_ms)
      assert Map.has_key?(tenant, :http2_max_connections_per_host)
      assert Map.has_key?(tenant, :http2_busy_threshold)
      assert Map.has_key?(tenant, :http2_queue_timeout_ms)
      assert Map.has_key?(tenant, :read_timeout_ms)

      # Default values should be nil (use global default)
      assert tenant.http1_pool_size == nil
      assert tenant.http1_pool_timeout_ms == nil
      assert tenant.http1_idle_timeout_ms == nil
      assert tenant.http2_max_connections_per_host == nil
      assert tenant.http2_busy_threshold == nil
      assert tenant.http2_queue_timeout_ms == nil
      assert tenant.read_timeout_ms == nil
    end
  end

  describe "update_pool_settings action" do
    setup do
      {:ok, tenant} =
        Tenant
        |> Ash.Changeset.for_create(:create, %{name: "Test Tenant #{System.unique_integer()}"})
        |> Ash.create(authorize?: false)

      {:ok, tenant: tenant}
    end

    test "updates http1_pool_size", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{http1_pool_size: 20})
        |> Ash.update(authorize?: false)

      assert updated.http1_pool_size == 20
    end

    test "updates http1_pool_timeout_ms", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{http1_pool_timeout_ms: 10_000})
        |> Ash.update(authorize?: false)

      assert updated.http1_pool_timeout_ms == 10_000
    end

    test "updates http1_idle_timeout_ms", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{http1_idle_timeout_ms: 30_000})
        |> Ash.update(authorize?: false)

      assert updated.http1_idle_timeout_ms == 30_000
    end

    test "updates http2_max_connections_per_host", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{http2_max_connections_per_host: 8})
        |> Ash.update(authorize?: false)

      assert updated.http2_max_connections_per_host == 8
    end

    test "updates http2_busy_threshold", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{http2_busy_threshold: 0.9})
        |> Ash.update(authorize?: false)

      assert updated.http2_busy_threshold == 0.9
    end

    test "updates http2_queue_timeout_ms", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{http2_queue_timeout_ms: 10_000})
        |> Ash.update(authorize?: false)

      assert updated.http2_queue_timeout_ms == 10_000
    end

    test "updates read_timeout_ms", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{read_timeout_ms: 60_000})
        |> Ash.update(authorize?: false)

      assert updated.read_timeout_ms == 60_000
    end

    test "updates inbound_body_min_rate_bytes_per_sec, and 0 (disabled) is a valid value",
         %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{
          inbound_body_min_rate_bytes_per_sec: 2_000
        })
        |> Ash.update(authorize?: false)

      assert updated.inbound_body_min_rate_bytes_per_sec == 2_000

      {:ok, disabled} =
        updated
        |> Ash.Changeset.for_update(:update_pool_settings, %{
          inbound_body_min_rate_bytes_per_sec: 0
        })
        |> Ash.update(authorize?: false)

      assert disabled.inbound_body_min_rate_bytes_per_sec == 0

      assert {:error, _} =
               tenant
               |> Ash.Changeset.for_update(:update_pool_settings, %{
                 inbound_body_min_rate_bytes_per_sec: -1
               })
               |> Ash.update(authorize?: false)
    end

    test "updates multiple settings at once", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{
          http1_pool_size: 25,
          http2_max_connections_per_host: 10,
          read_timeout_ms: 45_000
        })
        |> Ash.update(authorize?: false)

      assert updated.http1_pool_size == 25
      assert updated.http2_max_connections_per_host == 10
      assert updated.read_timeout_ms == 45_000
    end

    test "can reset setting to nil (use global default)", %{tenant: tenant} do
      # First set a value
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{http1_pool_size: 20})
        |> Ash.update(authorize?: false)

      assert updated.http1_pool_size == 20

      # Then reset to nil
      {:ok, reset} =
        updated
        |> Ash.Changeset.for_update(:update_pool_settings, %{http1_pool_size: nil})
        |> Ash.update(authorize?: false)

      assert reset.http1_pool_size == nil
    end
  end

  describe "validation constraints" do
    setup do
      {:ok, tenant} =
        Tenant
        |> Ash.Changeset.for_create(:create, %{name: "Test Tenant #{System.unique_integer()}"})
        |> Ash.create(authorize?: false)

      {:ok, tenant: tenant}
    end

    test "rejects http1_pool_size below minimum (1)", %{tenant: tenant} do
      result =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{http1_pool_size: 0})
        |> Ash.update(authorize?: false)

      assert match?({:error, _}, result)
    end

    test "rejects http1_pool_size above maximum (200)", %{tenant: tenant} do
      result =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{http1_pool_size: 201})
        |> Ash.update(authorize?: false)

      assert match?({:error, _}, result)
    end

    test "rejects http1_pool_timeout_ms below minimum (100)", %{tenant: tenant} do
      result =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{http1_pool_timeout_ms: 50})
        |> Ash.update(authorize?: false)

      assert match?({:error, _}, result)
    end

    test "rejects http2_busy_threshold below minimum (0.1)", %{tenant: tenant} do
      result =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{http2_busy_threshold: 0.05})
        |> Ash.update(authorize?: false)

      assert match?({:error, _}, result)
    end

    test "rejects http2_busy_threshold above maximum (1.0)", %{tenant: tenant} do
      result =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{http2_busy_threshold: 1.5})
        |> Ash.update(authorize?: false)

      assert match?({:error, _}, result)
    end

    test "accepts http2_queue_timeout_ms of 0 (disable queuing)", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{http2_queue_timeout_ms: 0})
        |> Ash.update(authorize?: false)

      assert updated.http2_queue_timeout_ms == 0
    end
  end
end
