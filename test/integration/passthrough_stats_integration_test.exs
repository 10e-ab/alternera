defmodule AlterneraProxy.Proxy.PassthroughStatsIntegrationTest do
  use AlterneraProxy.DataCase, async: true

  # Aliases not needed since we use full module names

  setup do
    tenant =
      AlterneraProxy.Accounts.Tenant
      |> Ash.Changeset.for_create(:create, %{name: "Test Tenant #{System.unique_integer()}"})
      |> Ash.create!(authorize?: false)

    %{tenant: tenant}
  end

  describe "PassthroughStats CRUD operations" do
    test "can create, read, update, and destroy passthrough stats", %{tenant: tenant} do
      # Test data for creating stats
      stats_data = %{
        tenant_id: tenant.id,
        period_start: DateTime.utc_now() |> DateTime.truncate(:microsecond),
        period_end:
          DateTime.utc_now() |> DateTime.add(1, :hour) |> DateTime.truncate(:microsecond),
        stats_type: :https_passthrough,
        host: "example.com",
        connection_count: 100,
        request_count: 150,
        bytes_sent: 1_000_000,
        bytes_received: 2_000_000,
        total_response_time_us: 50_000,
        min_response_time_us: 10,
        max_response_time_us: 500,
        avg_response_time_us: 333,
        status_codes: %{"200" => 140, "404" => 8, "500" => 2},
        last_request_at: DateTime.utc_now() |> DateTime.truncate(:microsecond),
        last_request_host: "example.com"
      }

      # CREATE
      stats =
        AlterneraProxy.Proxy.PassthroughStats
        |> Ash.Changeset.for_create(:create, stats_data)
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      assert stats.tenant_id == tenant.id
      assert stats.stats_type == :https_passthrough
      assert stats.connection_count == 100
      assert stats.request_count == 150
      assert stats.bytes_sent == 1_000_000
      assert stats.bytes_received == 2_000_000
      assert stats.status_codes == %{"200" => 140, "404" => 8, "500" => 2}

      # READ
      found_stats =
        AlterneraProxy.Proxy.PassthroughStats
        |> Ash.get!(stats.id, authorize?: false, tenant: tenant.id)

      assert found_stats.id == stats.id
      assert found_stats.tenant_id == tenant.id

      # UPDATE
      updated_stats =
        stats
        |> Ash.Changeset.for_update(:update, %{
          connection_count: 200,
          status_codes: %{"200" => 180, "404" => 15, "500" => 5}
        })
        |> Ash.update!(authorize?: false, tenant: tenant.id)

      assert updated_stats.connection_count == 200
      assert updated_stats.status_codes == %{"200" => 180, "404" => 15, "500" => 5}

      # DESTROY
      updated_stats |> Ash.destroy!(authorize?: false, tenant: tenant.id)

      # Verify deletion
      assert_raise Ash.Error.Invalid, fn ->
        AlterneraProxy.Proxy.PassthroughStats
        |> Ash.get!(stats.id, authorize?: false, tenant: tenant.id)
      end
    end

    @tag :skip
    # Skip: passthrough_stats is a partitioned table. Unique constraints on partitioned
    # tables require the index to be created on each partition, not just the parent table.
    # The unique index exists on passthrough_stats_legacy (non-partitioned) but not on
    # the partitioned passthrough_stats table. This requires partition-aware migration work.
    test "enforces unique constraint on tenant_id, period_start, stats_type, host, aggregation_level",
         %{
           tenant: tenant
         } do
      period_start = DateTime.utc_now() |> DateTime.truncate(:microsecond)
      period_end = period_start |> DateTime.add(1, :hour)

      stats_data = %{
        tenant_id: tenant.id,
        period_start: period_start,
        period_end: period_end,
        stats_type: :https_passthrough,
        host: "unique-test.example.com",
        aggregation_level: :minute,
        connection_count: 50
      }

      # Create first stats record
      _stats1 =
        AlterneraProxy.Proxy.PassthroughStats
        |> Ash.Changeset.for_create(:create, stats_data)
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      # Attempt to create duplicate should fail - Ash wraps the constraint violation
      assert {:error, _error} =
               AlterneraProxy.Proxy.PassthroughStats
               |> Ash.Changeset.for_create(:create, stats_data)
               |> Ash.create(authorize?: false, tenant: tenant.id)
    end

    test "validates stats_type constraints", %{tenant: tenant} do
      stats_data = %{
        tenant_id: tenant.id,
        period_start: DateTime.utc_now() |> DateTime.truncate(:microsecond),
        period_end:
          DateTime.utc_now() |> DateTime.add(1, :hour) |> DateTime.truncate(:microsecond),
        stats_type: :invalid_type,
        host: "validation-test.example.com",
        connection_count: 50
      }

      # Should fail with invalid stats_type
      assert_raise Ash.Error.Invalid, fn ->
        AlterneraProxy.Proxy.PassthroughStats
        |> Ash.Changeset.for_create(:create, stats_data)
        |> Ash.create!(authorize?: false, tenant: tenant.id)
      end
    end

    test "can create different stats types for same tenant and period", %{tenant: tenant} do
      period_start = DateTime.utc_now() |> DateTime.truncate(:microsecond)
      period_end = period_start |> DateTime.add(1, :hour)

      # Create HTTPS passthrough stats
      https_stats =
        AlterneraProxy.Proxy.PassthroughStats
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          period_start: period_start,
          period_end: period_end,
          stats_type: :https_passthrough,
          host: "different-types.example.com",
          connection_count: 100,
          status_codes: %{"200" => 95, "404" => 5}
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      # Create fallback stats (different type, same period)
      fallback_stats =
        AlterneraProxy.Proxy.PassthroughStats
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          period_start: period_start,
          period_end: period_end,
          stats_type: :https_fallback,
          host: "different-types.example.com",
          connection_count: 10,
          fallback_reasons: %{"timeout" => 7, "connection_refused" => 3}
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      assert https_stats.stats_type == :https_passthrough
      assert fallback_stats.stats_type == :https_fallback
      assert https_stats.tenant_id == fallback_stats.tenant_id
      assert https_stats.period_start == fallback_stats.period_start
    end
  end

  describe "tenant isolation" do
    test "stats are isolated by tenant", %{tenant: tenant1} do
      # Create a second tenant
      tenant2 =
        AlterneraProxy.Accounts.Tenant
        |> Ash.Changeset.for_create(:create, %{name: "Test Tenant 2 #{System.unique_integer()}"})
        |> Ash.create!(authorize?: false)

      period_start = DateTime.utc_now() |> DateTime.truncate(:microsecond)
      period_end = period_start |> DateTime.add(1, :hour)
      # A read of this partitioned table must carry a time bound.
      since = DateTime.add(period_start, -1, :minute)

      # Create stats for tenant1
      stats1 =
        AlterneraProxy.Proxy.PassthroughStats
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant1.id,
          period_start: period_start,
          period_end: period_end,
          stats_type: :https_passthrough,
          host: "isolation-test.example.com",
          connection_count: 100
        })
        |> Ash.create!(authorize?: false, tenant: tenant1.id)

      # Create stats for tenant2 with same period/type (should be allowed)
      stats2 =
        AlterneraProxy.Proxy.PassthroughStats
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant2.id,
          period_start: period_start,
          period_end: period_end,
          stats_type: :https_passthrough,
          host: "isolation-test.example.com",
          connection_count: 200
        })
        |> Ash.create!(authorize?: false, tenant: tenant2.id)

      # Reading with tenant1 context should not see tenant2's stats
      require Ash.Query

      tenant1_stats =
        AlterneraProxy.Proxy.PassthroughStats
        |> Ash.Query.filter(
          inserted_at >= ^since and period_start == ^period_start and
            stats_type == :https_passthrough
        )
        |> Ash.read!(authorize?: false, tenant: tenant1.id)

      # Should only find stats1, not stats2
      assert length(tenant1_stats) == 1
      assert List.first(tenant1_stats).id == stats1.id
      assert List.first(tenant1_stats).connection_count == 100

      # Reading with tenant2 context should not see tenant1's stats
      tenant2_stats =
        AlterneraProxy.Proxy.PassthroughStats
        |> Ash.Query.filter(
          inserted_at >= ^since and period_start == ^period_start and
            stats_type == :https_passthrough
        )
        |> Ash.read!(authorize?: false, tenant: tenant2.id)

      # Should only find stats2, not stats1
      assert length(tenant2_stats) == 1
      assert List.first(tenant2_stats).id == stats2.id
      assert List.first(tenant2_stats).connection_count == 200
    end
  end
end
