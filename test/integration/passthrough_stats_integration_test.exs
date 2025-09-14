defmodule ReactiveProxy.Proxy.PassthroughStatsIntegrationTest do
  use ReactiveProxy.DataCase, async: true

  # Aliases not needed since we use full module names

  @moduletag :integration

  setup do
    tenant =
      ReactiveProxy.Accounts.Tenant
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
        stats_type: :http,
        connection_count: 100,
        request_count: 150,
        bytes_sent: 1_000_000,
        bytes_received: 2_000_000,
        total_response_time_ms: 50_000,
        min_response_time_ms: 10,
        max_response_time_ms: 500,
        avg_response_time_ms: 333,
        status_codes: %{"200" => 140, "404" => 8, "500" => 2},
        top_hosts: %{"example.com" => 75, "api.example.com" => 50, "cdn.example.com" => 25},
        last_request_at: DateTime.utc_now() |> DateTime.truncate(:microsecond),
        last_request_host: "example.com"
      }

      # CREATE
      stats =
        ReactiveProxy.Proxy.PassthroughStats
        |> Ash.Changeset.for_create(:create, stats_data)
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      assert stats.tenant_id == tenant.id
      assert stats.stats_type == :http
      assert stats.connection_count == 100
      assert stats.request_count == 150
      assert stats.bytes_sent == 1_000_000
      assert stats.bytes_received == 2_000_000
      assert stats.status_codes == %{"200" => 140, "404" => 8, "500" => 2}

      assert stats.top_hosts == %{
               "example.com" => 75,
               "api.example.com" => 50,
               "cdn.example.com" => 25
             }

      # READ
      found_stats =
        ReactiveProxy.Proxy.PassthroughStats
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
        |> Ash.update!(authorize?: false)

      assert updated_stats.connection_count == 200
      assert updated_stats.status_codes == %{"200" => 180, "404" => 15, "500" => 5}

      # DESTROY
      updated_stats |> Ash.destroy!(authorize?: false)

      # Verify deletion
      assert_raise Ash.Error.Invalid, fn ->
        ReactiveProxy.Proxy.PassthroughStats
        |> Ash.get!(stats.id, authorize?: false, tenant: tenant.id)
      end
    end

    test "enforces unique constraint on tenant_id, period_start, stats_type", %{tenant: tenant} do
      period_start = DateTime.utc_now() |> DateTime.truncate(:microsecond)
      period_end = period_start |> DateTime.add(1, :hour)

      stats_data = %{
        tenant_id: tenant.id,
        period_start: period_start,
        period_end: period_end,
        stats_type: :intentional,
        connection_count: 50
      }

      # Create first stats record
      _stats1 =
        ReactiveProxy.Proxy.PassthroughStats
        |> Ash.Changeset.for_create(:create, stats_data)
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      # Attempt to create duplicate should fail
      assert_raise Ash.Error.Unknown, fn ->
        ReactiveProxy.Proxy.PassthroughStats
        |> Ash.Changeset.for_create(:create, stats_data)
        |> Ash.create!(authorize?: false, tenant: tenant.id)
      end
    end

    test "validates stats_type constraints", %{tenant: tenant} do
      stats_data = %{
        tenant_id: tenant.id,
        period_start: DateTime.utc_now() |> DateTime.truncate(:microsecond),
        period_end:
          DateTime.utc_now() |> DateTime.add(1, :hour) |> DateTime.truncate(:microsecond),
        stats_type: :invalid_type,
        connection_count: 50
      }

      # Should fail with invalid stats_type
      assert_raise Ash.Error.Invalid, fn ->
        ReactiveProxy.Proxy.PassthroughStats
        |> Ash.Changeset.for_create(:create, stats_data)
        |> Ash.create!(authorize?: false, tenant: tenant.id)
      end
    end

    test "can create different stats types for same tenant and period", %{tenant: tenant} do
      period_start = DateTime.utc_now() |> DateTime.truncate(:microsecond)
      period_end = period_start |> DateTime.add(1, :hour)

      # Create HTTP stats
      http_stats =
        ReactiveProxy.Proxy.PassthroughStats
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          period_start: period_start,
          period_end: period_end,
          stats_type: :http,
          connection_count: 100,
          status_codes: %{"200" => 95, "404" => 5}
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      # Create fallback stats (different type, same period)
      fallback_stats =
        ReactiveProxy.Proxy.PassthroughStats
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          period_start: period_start,
          period_end: period_end,
          stats_type: :fallback,
          connection_count: 10,
          fallback_reasons: %{"timeout" => 7, "connection_refused" => 3}
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      assert http_stats.stats_type == :http
      assert fallback_stats.stats_type == :fallback
      assert http_stats.tenant_id == fallback_stats.tenant_id
      assert http_stats.period_start == fallback_stats.period_start
    end
  end

  describe "tenant isolation" do
    test "stats are isolated by tenant", %{tenant: tenant1} do
      # Create a second tenant
      tenant2 =
        ReactiveProxy.Accounts.Tenant
        |> Ash.Changeset.for_create(:create, %{name: "Test Tenant 2 #{System.unique_integer()}"})
        |> Ash.create!(authorize?: false)

      period_start = DateTime.utc_now() |> DateTime.truncate(:microsecond)
      period_end = period_start |> DateTime.add(1, :hour)

      # Create stats for tenant1
      stats1 =
        ReactiveProxy.Proxy.PassthroughStats
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant1.id,
          period_start: period_start,
          period_end: period_end,
          stats_type: :http,
          connection_count: 100
        })
        |> Ash.create!(authorize?: false, tenant: tenant1.id)

      # Create stats for tenant2 with same period/type (should be allowed)
      stats2 =
        ReactiveProxy.Proxy.PassthroughStats
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant2.id,
          period_start: period_start,
          period_end: period_end,
          stats_type: :http,
          connection_count: 200
        })
        |> Ash.create!(authorize?: false, tenant: tenant2.id)

      # Reading with tenant1 context should not see tenant2's stats
      require Ash.Query

      tenant1_stats =
        ReactiveProxy.Proxy.PassthroughStats
        |> Ash.Query.filter(period_start == ^period_start and stats_type == :http)
        |> Ash.read!(authorize?: false, tenant: tenant1.id)

      # Should only find stats1, not stats2
      assert length(tenant1_stats) == 1
      assert List.first(tenant1_stats).id == stats1.id
      assert List.first(tenant1_stats).connection_count == 100

      # Reading with tenant2 context should not see tenant1's stats
      tenant2_stats =
        ReactiveProxy.Proxy.PassthroughStats
        |> Ash.Query.filter(period_start == ^period_start and stats_type == :http)
        |> Ash.read!(authorize?: false, tenant: tenant2.id)

      # Should only find stats2, not stats1
      assert length(tenant2_stats) == 1
      assert List.first(tenant2_stats).id == stats2.id
      assert List.first(tenant2_stats).connection_count == 200
    end
  end
end
