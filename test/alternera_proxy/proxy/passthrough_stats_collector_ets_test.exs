defmodule AlterneraProxy.Proxy.PassthroughStatsCollectorEtsTest do
  # Uses unique tenant IDs per test, safe for parallel execution
  use ExUnit.Case, async: true

  import AlterneraProxy.TestHelpers, only: [assert_eventually: 2]

  alias AlterneraProxy.Proxy.PassthroughStatsCollector

  describe "ETS table management with tenant isolation" do
    setup do
      # Tests use unique tenant IDs so no cleanup needed
      # Each test is isolated by its unique tenant_id
      {:ok, []}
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
              response_time_us: i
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

  describe "public API" do
    test "get_current_stats/1 returns stats for specific tenant" do
      tenant_id = Ecto.UUID.generate()

      # First record some data
      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :https_passthrough,
        host: "test.com",
        bytes_sent: 100,
        bytes_received: 200
      })

      # GenServer.call guarantees the preceding cast has been processed first (mailbox ordering)
      stats = PassthroughStatsCollector.get_current_stats(tenant_id)

      assert is_map(stats)
      assert Map.has_key?(stats, :intentional)
      assert Map.has_key?(stats, :fallback)
      assert Map.has_key?(stats, :http)
    end

    # A paused monitor freezes the host list at the pause anchor; the summary
    # cards above it read from here and have to be cut off at the same instant,
    # or the tab shows totals that include traffic the table below excludes.
    test "get_stats_for_time_range/3 ends the window at :until" do
      tenant_id = Ecto.UUID.generate()

      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :https_passthrough,
        host: "example.com",
        bytes_sent: 1024,
        bytes_received: 2048
      })

      # Anchored an hour ago: traffic recorded just now falls outside the window
      frozen =
        PassthroughStatsCollector.get_stats_for_time_range(tenant_id, 60,
          until: DateTime.add(DateTime.utc_now(), -1, :hour)
        )

      live = PassthroughStatsCollector.get_stats_for_time_range(tenant_id, 60)

      assert live.intentional.connections > 0
      assert frozen.intentional.connections == 0
    end

    # Bytes used to be kept per type only, then split across the minute's
    # hosts by connection count: a host with one small tunnel was given half
    # of a neighbour's large transfer.
    test "get_all_hosts/2 gives each host its own bytes" do
      tenant_id = Ecto.UUID.generate()

      record_tunnel(tenant_id, "big.example.test", 9000, 90_000)
      record_tunnel(tenant_id, "small.example.test", 100, 1000)

      hosts = hosts_by_name(tenant_id)

      assert {hosts["big.example.test"].bytes_sent, hosts["big.example.test"].bytes_received} ==
               {9000, 90_000}

      assert {hosts["small.example.test"].bytes_sent, hosts["small.example.test"].bytes_received} ==
               {100, 1000}
    end

    # A tunnel is recorded twice: its connection when it opens
    # (`Connect.count_passthrough_connection/4`, through the telemetry
    # handler) and its bytes when it closes (`Connect.tunnel_data/5`). Both
    # used to count a connection, so every tunnel showed as two.
    test "a tunnel's open and close records count one connection, with its bytes" do
      tenant_id = Ecto.UUID.generate()

      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :https_passthrough,
        host: "once.example.test",
        connection_count: 1,
        bytes_sent: 0,
        bytes_received: 0
      })

      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :https_passthrough,
        host: "once.example.test",
        connection_count: 0,
        bytes_sent: 600,
        bytes_received: 8000
      })

      stats = PassthroughStatsCollector.get_current_stats(tenant_id)
      assert stats.intentional.connections == 1

      host = hosts_by_name(tenant_id)["once.example.test"]
      assert host.connection_count == 1
      assert {host.bytes_sent, host.bytes_received} == {600, 8000}
    end

    # A tunnel that outlives its minute has its bytes recorded in a later
    # one, which may count no connection at all; the flush keeps that
    # minute's bytes rather than skipping it for having no connections.
    test "a minute with a tunnel's bytes and no connection still flushes them" do
      tenant_id = Ecto.UUID.generate()

      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :https_passthrough,
        host: "long.example.test",
        connection_count: 0,
        bytes_sent: 700,
        bytes_received: 9000
      })

      PassthroughStatsCollector.get_current_stats(tenant_id)

      [{{^tenant_id, period}, stats}] =
        :ets.tab2list(:passthrough_stats)
        |> Enum.filter(fn {{tid, _period}, _stats} -> tid == tenant_id end)

      assert [row] =
               PassthroughStatsCollector.https_passthrough_rows(
                 tenant_id,
                 period,
                 stats.intentional
               )

      assert %{host: "long.example.test", connection_count: 0} = row
      assert {row.bytes_sent, row.bytes_received} == {700, 9000}

      empty = %{connections: 0, bytes_sent: 0, bytes_received: 0, hosts: %{}}
      assert PassthroughStatsCollector.https_passthrough_rows(tenant_id, period, empty) == []
    end

    # An entry written before bytes were counted per host survives a code
    # reload in ETS; it keeps the share it would have been stored with.
    test "a count-only host entry gets the type's bytes split by count" do
      tenant_id = Ecto.UUID.generate()

      # One record, so one minute's entry, rewritten in the old shape.
      record_tunnel(tenant_id, "a.example.test", 0, 0)

      [{key, stats}] =
        :ets.tab2list(:passthrough_stats)
        |> Enum.filter(fn {{tid, _period}, _stats} -> tid == tenant_id end)

      legacy = %{
        connections: 2,
        bytes_sent: 400,
        bytes_received: 4000,
        hosts: %{"a.example.test" => 1, "b.example.test" => %{count: 1, reasons: %{}}}
      }

      :ets.insert(:passthrough_stats, {key, %{stats | intentional: legacy}})

      hosts = hosts_by_name(tenant_id)

      assert hosts["a.example.test"].bytes_sent == 200
      assert hosts["b.example.test"].bytes_received == 2000
    end
  end

  defp record_tunnel(tenant_id, host, bytes_sent, bytes_received) do
    PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
      type: :https_passthrough,
      host: host,
      bytes_sent: bytes_sent,
      bytes_received: bytes_received
    })

    # A call after the cast: the record is in before the read.
    PassthroughStatsCollector.get_current_stats(tenant_id)
  end

  defp hosts_by_name(tenant_id) do
    PassthroughStatsCollector.get_all_hosts(tenant_id, time_range: 60).hosts
    |> Map.new(&{&1.host, &1})
  end
end
