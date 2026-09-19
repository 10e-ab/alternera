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

      assert length(queue_samples) == 50
    end

    # The reservoir caps what ONE drain returns; a window is drained into many
    # times a minute (every read, every 5 s pool tick), so the window has to
    # hold the cap itself. One writer fills one scheduler's share per drain,
    # so it takes more than `schedulers` reads to get past the cap.
    test "request counts stay exact while the latency list stops at the cap",
         %{tenant_id: tenant_id} do
      cap = MetricsAccumulator.sample_cap()
      per_read = div(cap, :erlang.system_info(:schedulers)) + 50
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
      assert length(last.latency) == cap
    end

    test "an event without a tenant is dropped, not attributed" do
      :telemetry.execute(@total_request, %{duration: 1_000}, %{protocol: :http1})
      assert %{tenants: tenants} = PerformanceMetrics.get_metrics()
      assert tenants == %{}
    end
  end
end
