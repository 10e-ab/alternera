defmodule ReactiveProxy.Proxy.PassthroughStatsCollectorEtsTest do
  # Uses unique tenant IDs per test, safe for parallel execution
  use ExUnit.Case, async: true

  import ReactiveProxy.TestHelpers, only: [assert_eventually: 2]

  alias ReactiveProxy.Proxy.PassthroughStatsCollector

  describe "ETS table management with tenant isolation" do
    setup do
      # Tests use unique tenant IDs so no cleanup needed
      # Each test is isolated by its unique tenant_id
      {:ok, []}
    end

    test "creates ETS table on init" do
      # This will fail initially as implementation doesn't exist
      assert :ets.whereis(:passthrough_stats) != :undefined
    end

    test "ETS keys include tenant_id as first element" do
      tenant_id = Ecto.UUID.generate()

      # Record some data
      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :https_passthrough,
        host: "test.com"
      })

      # Poll until the GenServer has processed the cast and written to ETS
      tenant_entries =
        assert_eventually(
          fn ->
            entries =
              :ets.tab2list(:passthrough_stats)
              |> Enum.filter(fn {{tid, _period}, _data} -> tid == tenant_id end)

            assert entries != [], "Should have entries for this tenant"
            entries
          end,
          timeout: 200
        )

      # Verify all this tenant's entries have the correct tenant_id as first key element
      for {{key_tenant_id, _period}, _value} <- tenant_entries do
        assert key_tenant_id == tenant_id
      end
    end

    test "different tenants have separate ETS entries" do
      tenant1_id = Ecto.UUID.generate()
      tenant2_id = Ecto.UUID.generate()

      # Record for tenant 1
      PassthroughStatsCollector.record_passthrough_request(tenant1_id, %{
        type: :http_passthrough,
        host: "tenant1.com",
        request_count: 1
      })

      # Record for tenant 2
      PassthroughStatsCollector.record_passthrough_request(tenant2_id, %{
        type: :http_passthrough,
        host: "tenant2.com",
        request_count: 1
      })

      # get_current_stats is a call — it's enqueued after both casts, so both are processed first
      stats1 = PassthroughStatsCollector.get_current_stats(tenant1_id)
      stats2 = PassthroughStatsCollector.get_current_stats(tenant2_id)

      # Verify isolation
      assert stats1 != stats2
      refute stats1.http.hosts["tenant2.com"]
      refute stats2.http.hosts["tenant1.com"]
    end

    test "ETS entries use {tenant_id, period_minute} as key" do
      tenant_id = Ecto.UUID.generate()

      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :https_fallback,
        host: "failed.com",
        reason: :ssl_handshake_failed
      })

      # Poll until the GenServer has processed the cast and written to ETS
      tenant_entries =
        assert_eventually(
          fn ->
            entries =
              :ets.tab2list(:passthrough_stats)
              |> Enum.filter(fn {{tid, _period}, _data} -> tid == tenant_id end)

            assert entries != [], "No entries found for tenant"
            entries
          end,
          timeout: 200
        )

      for {{_tid, period}, _data} <- tenant_entries do
        assert %DateTime{} = period,
               "Period should be a DateTime"
      end
    end

    test "ETS operations are atomic" do
      tenant_id = Ecto.UUID.generate()

      # Simulate concurrent updates (will fail initially)
      tasks =
        for i <- 1..100 do
          Task.async(fn ->
            PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
              type: :http_passthrough,
              host: "concurrent.com",
              request_count: 1,
              response_time_ms: i
            })
          end)
        end

      Task.await_many(tasks)

      # Verify data integrity
      stats = PassthroughStatsCollector.get_current_stats(tenant_id)
      assert stats.http.requests == 100
    end

    # Note: Testing automatic cleanup of old entries would require either:
    # 1. Time manipulation (e.g., using a time mock)
    # 2. Waiting 2+ hours (not practical)
    # 3. A test-specific function that allows custom timestamps
    # The cleanup_old_entries/0 function works in production based on period_minute
    # derived from the current time when records are created.
  end
end
