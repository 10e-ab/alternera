defmodule AlterneraProxy.Telemetry.MetricsAccumulatorTest do
  @moduledoc """
  The per-request metrics path: counted by the emitting process in
  `MetricsAccumulator`, folded into `PerformanceMetrics`' windows on read.

  What is pinned here is the contract that made the change worth making:

    * a per-request event never becomes a message to the singleton — that
      queue is what fell 109,000 deep under load;
    * counters stay EXACT however many processes write at once;
    * duration series are histograms: a window holds a bounded set of
      buckets however much traffic it saw, and counts every value.

  `async: false`: one named table and one singleton GenServer. A DataCase
  with a real tenant because `reset` and `disable` flush the window to the
  database.
  """
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Telemetry.MetricsAccumulator
  alias AlterneraProxy.Telemetry.PerformanceMetrics

  @total_request [:alternera_proxy, :hot_path, :total_request]
  @traffic_repo_query [:alternera_proxy, :traffic_repo, :query]
  @h2_init [:alternera_proxy, :streaming, :h2_holder, :init]

  setup do
    MetricsAccumulator.clear()
    on_exit(&MetricsAccumulator.clear/0)
    :ok
  end

  describe "histograms" do
    test "four buckets to a doubling" do
      assert MetricsAccumulator.bucket(0) == 0
      assert MetricsAccumulator.bucket(0.5) == 0
      assert MetricsAccumulator.bucket(1) == 1
      assert MetricsAccumulator.bucket(2) == 5
      assert MetricsAccumulator.bucket(1_024) == 41
      # A bucket spans 2^(1/4), about 19%: from 1,024 up to 1,217.
      assert MetricsAccumulator.bucket(1_217) == 41
      assert MetricsAccumulator.bucket(1_218) == 42
      assert MetricsAccumulator.bucket(1_023) == 40
    end

    test "exact under concurrent writers, taken by a drain, with exact sums" do
      1..20
      |> Task.async_stream(
        fn _ ->
          for v <- 1..100,
              do:
                MetricsAccumulator.histogram(
                  "tenant-h",
                  :pipeline_request,
                  v,
                  MetricsAccumulator.shard()
                )
        end,
        max_concurrency: 20
      )
      |> Stream.run()

      assert %{"tenant-h" => %{histograms: %{pipeline_request: histogram}}} =
               MetricsAccumulator.drain()

      assert Enum.sum(for {_b, {n, _s}} <- histogram, do: n) == 2_000
      assert Enum.sum(for {_b, {_n, s}} <- histogram, do: s) == 20 * 5_050
      assert MetricsAccumulator.drain() == %{}
    end

    test "stats: an exact average, percentiles within their bucket" do
      shard = MetricsAccumulator.shard()
      for v <- 1..1_000, do: MetricsAccumulator.histogram(:system, :h, v, shard)
      %{system: %{histograms: %{h: histogram}}} = MetricsAccumulator.drain()

      stats = MetricsAccumulator.histogram_stats(histogram)
      assert stats.count == 1_000
      assert stats.avg == 500.5
      assert_in_delta stats.p50, 500, 500 * 0.19
      assert_in_delta stats.p95, 950, 950 * 0.19
      assert_in_delta stats.p99, 990, 990 * 0.19
      assert_in_delta stats.max, 1_000, 1_000 * 0.19

      assert MetricsAccumulator.histogram_stats(%{}) ==
               %{count: 0, avg: 0.0, p50: 0.0, p95: 0.0, p99: 0.0, max: 0.0}
    end
  end

  describe "MetricsAccumulator" do
    test "counters are exact under concurrent writers, and a drain empties them" do
      1..20
      |> Task.async_stream(
        fn _ ->
          for _ <- 1..500 do
            MetricsAccumulator.count("tenant-a", :total_requests)
            MetricsAccumulator.rps("tenant-a", 1_700_000_000)
          end
        end,
        timeout: :infinity
      )
      |> Stream.run()

      MetricsAccumulator.count(:system, :db_main_queue_timeouts, 3)

      assert %{
               "tenant-a" => %{counts: %{total_requests: 10_000}, rps: %{1_700_000_000 => 10_000}},
               system: %{counts: %{db_main_queue_timeouts: 3}}
             } = MetricsAccumulator.drain()

      assert MetricsAccumulator.drain() == %{}
    end

    test "a series' histogram stays a bounded set of buckets" do
      for value <- 1..100_000, do: MetricsAccumulator.histogram("tenant-a", :latency, value)

      assert %{"tenant-a" => %{histograms: %{latency: histogram}}} = MetricsAccumulator.drain()
      assert Enum.sum(for {_b, {n, _s}} <- histogram, do: n) == 100_000
      # Four buckets to a doubling: 1..100,000 is under 17 doublings.
      assert map_size(histogram) <= 4 * 17 + 1
    end
  end

  describe "PerformanceMetrics with the accumulator" do
    setup do
      PerformanceMetrics.enable()
      PerformanceMetrics.reset()

      # Disabled is the default; see the same line in PerformanceMetricsV2Test.
      on_exit(&PerformanceMetrics.disable/0)

      %{tenant_id: create_tenant(%{}).id}
    end

    test "per-request events never queue on the singleton; rare ones still do", %{
      tenant_id: tenant_id
    } do
      pid = Process.whereis(PerformanceMetrics)
      :ok = :sys.suspend(pid)

      try do
        # Ecto's real metadata carries the bulk-insert parameters; the message
        # path copied all of it into the mailbox to read `queue_time`.
        big = %{params: List.duplicate(String.duplicate("x", 1_000), 100), result: {:ok, nil}}

        for _ <- 1..50 do
          :telemetry.execute(@total_request, %{duration: 1_000}, %{
            tenant_id: tenant_id,
            protocol: :http2,
            status_class: :s2xx
          })

          :telemetry.execute(@traffic_repo_query, %{queue_time: 1_000}, big)
        end

        assert {:message_queue_len, 0} = Process.info(pid, :message_queue_len)

        :telemetry.execute(@h2_init, %{}, %{tenant_id: tenant_id})
        assert {:message_queue_len, 1} = Process.info(pid, :message_queue_len)
      after
        :ok = :sys.resume(pid)
      end

      assert %{
               tenants: %{^tenant_id => %{total_requests: 50, h2_connections_opened: 1}},
               system: %{db_traffic_queue: queue_histogram}
             } = PerformanceMetrics.get_metrics()

      # At least this test's 50: the query event is global, and a query
      # another process ran meanwhile (a recorder flush) adds its value.
      assert Enum.sum(for {_b, {n, _s}} <- queue_histogram, do: n) >= 50
    end

    # A window is read many times a minute (every read, every 5 s pool tick),
    # and each read takes what the accumulator holds: across reads, every
    # request is in the window's counters and in its latency histogram, once.
    test "request counts and the latency histogram stay exact across reads",
         %{tenant_id: tenant_id} do
      per_read = 250
      reads = 6

      windows =
        for _ <- 1..reads do
          for _ <- 1..per_read do
            :telemetry.execute(@total_request, %{duration: 1_000}, %{
              tenant_id: tenant_id,
              protocol: :http1,
              status_class: :s5xx
            })
          end

          %{tenants: %{^tenant_id => window}} = PerformanceMetrics.get_metrics()
          window
        end

      last = List.last(windows)
      assert last.total_requests == reads * per_read
      assert last.http1_requests == reads * per_read
      assert last.responses_5xx == reads * per_read

      assert Enum.sum(for {_b, {n, _s}} <- last.latency, do: n) == reads * per_read
      assert Enum.sum(for {_b, {_n, s}} <- last.latency, do: s) == reads * per_read * 1_000
    end

    # Asserts on request counts, not on an empty tenant map: a pool left over
    # from an earlier module can still emit a gauge under its own tenant
    # (CI saw `pool_http2_registered` arrive here), which says nothing about
    # where THIS event went.
    test "an event without a tenant is dropped, not attributed" do
      %{tenants: before} = PerformanceMetrics.get_metrics()

      :telemetry.execute(@total_request, %{duration: 1_000}, %{protocol: :http1})

      assert %{tenants: tenants} = PerformanceMetrics.get_metrics()
      refute Map.has_key?(tenants, nil)
      assert request_count(tenants) == request_count(before)
    end
  end

  defp request_count(tenants) do
    tenants
    |> Map.values()
    |> Enum.map(&(Map.get(&1, :total_requests, 0) + Map.get(&1, :http1_requests, 0)))
    |> Enum.sum()
  end
end
