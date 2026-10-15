defmodule ReactiveProxy.Telemetry.MetricsAccumulatorTest do
  @moduledoc """
  The per-request metrics path: counted by the emitting process in
  `MetricsAccumulator`, folded into `PerformanceMetrics`' windows on read.

  What is pinned here is the contract that made the change worth making:

    * a per-request event never becomes a message to the singleton — that
      queue is what fell 109,000 deep under load;
    * counters stay EXACT however many processes write at once;
    * duration samples are capped, so a window cannot grow with traffic.

  `async: false`: one named table and one singleton GenServer. A DataCase
  with a real tenant because `reset` and `disable` flush the window to the
  database.
  """
  use ReactiveProxy.DataCase, async: false

  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Telemetry.MetricsAccumulator
  alias ReactiveProxy.Telemetry.PerformanceMetrics

  @total_request [:reactive_proxy, :hot_path, :total_request]
  @traffic_repo_query [:reactive_proxy, :traffic_repo, :query]
  @h2_init [:reactive_proxy, :streaming, :h2_holder, :init]

  setup do
    MetricsAccumulator.clear()
    on_exit(&MetricsAccumulator.clear/0)
    :ok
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

    # Rows are per scheduler, so ONE writing process fills one shard: its
    # reservoir is the per-scheduler share of the cap.
    test "a series keeps a bounded reservoir drawn from the whole run" do
      cap = MetricsAccumulator.sample_cap()
      per_scheduler = div(cap, :erlang.system_info(:schedulers))
      offered = cap * 3

      for value <- 1..offered, do: MetricsAccumulator.sample("tenant-a", :latency, value)

      assert %{"tenant-a" => %{samples: %{latency: samples}}} = MetricsAccumulator.drain()
      assert length(samples) >= per_scheduler
      assert length(samples) <= cap

      # A reservoir, not "the first N" and not "the last N": values from the
      # final third of the run are in it, and so are values from the first.
      assert Enum.any?(samples, &(&1 > cap * 2))
      assert Enum.any?(samples, &(&1 <= cap))
    end

    test "writers on every scheduler together stay under sample_cap/0" do
      cap = MetricsAccumulator.sample_cap()

      1..(:erlang.system_info(:schedulers) * 4)
      |> Task.async_stream(
        fn _ -> for v <- 1..cap, do: MetricsAccumulator.sample("tenant-a", :latency, v) end,
        timeout: :infinity
      )
      |> Stream.run()

      assert %{"tenant-a" => %{samples: %{latency: samples}}} = MetricsAccumulator.drain()
      assert length(samples) <= cap
    end
  end

  describe "a pipeline's series" do
    # A tenant may have a hundred busy pipelines, two series each.
    test "keep a tenth of a tenant's reservoir, and go with the window" do
      cap = MetricsAccumulator.pipeline_sample_cap()
      assert cap * 10 == MetricsAccumulator.sample_cap()

      scope = {"tenant-a", "pipeline-1"}
      for value <- 1..(cap * 3), do: MetricsAccumulator.sample(scope, :request, value)
      for value <- 1..(cap * 3), do: MetricsAccumulator.sample("tenant-a", :latency, value)

      assert %{
               ^scope => %{samples: %{request: pipeline}},
               "tenant-a" => %{samples: %{latency: tenant}}
             } = MetricsAccumulator.drain()

      # One writing process fills its scheduler's share of each cap.
      schedulers = :erlang.system_info(:schedulers)
      assert length(pipeline) == max(div(cap, schedulers), 1)
      assert length(tenant) == max(div(cap * 10, schedulers), 1)

      # The window's rotation takes every scope's samples, an idle
      # pipeline's included.
      MetricsAccumulator.clear_samples()
      assert MetricsAccumulator.drain() == %{}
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
               system: %{db_traffic_queue: queue_samples}
             } = PerformanceMetrics.get_metrics()

      # At least this test's 50: the query event is global, and a query
      # another process ran meanwhile (a recorder flush) adds its sample.
      assert length(queue_samples) >= 50
    end

    # A window is read many times a minute (every read, every 5 s pool tick),
    # and `drain/0` no longer empties the reservoirs — so the window's latency
    # list IS the reservoir, not an accumulation across reads.
    #
    # That makes the ceiling per-SHARD for a single writer: rows are keyed by
    # scheduler, one process writes on one scheduler, so it fills one shard's
    # share of the cap and no more. It used to reach the full cap by piling up
    # a fresh sample from every read, which is exactly the behaviour that
    # weighted the window toward its most recent seconds. Fewer samples that
    # are uniform over the whole window beat more samples that are not; real
    # traffic spreads over schedulers and approaches the full cap anyway (see
    # "writers on every scheduler together stay under sample_cap/0").
    test "request counts stay exact while the latency list stops at the shard cap",
         %{tenant_id: tenant_id} do
      cap = MetricsAccumulator.sample_cap()
      shard_cap = div(cap, :erlang.system_info(:schedulers))
      per_read = shard_cap + 50
      reads = :erlang.system_info(:schedulers) + 3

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
      assert Enum.all?(windows, &(length(&1.latency) <= cap))

      # One writing process fills one shard's reservoir — unless the scheduler
      # moves it mid-run, which a loaded node does, and then a second shard
      # fills too. Exactly `shard_cap` held only when nothing else was running.
      assert length(last.latency) >= shard_cap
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
