defmodule AlterneraProxy.Telemetry.PipelineMetricsTest do
  @moduledoc """
  What the pipelines cost, as the collector keeps it: per tenant, the
  `pipeline_*` columns of its snapshot row (every served exchange a pipeline
  applied to, its `pipeline_time` in three parts, the execution rows
  written), and per pipeline, a `pipeline_metric_snapshots` row. The range
  read folds a pipeline's minutes as the tenant aggregate folds a tenant's:
  counts summed, averages weighted by what they average over, the p95 the
  worst minute's.

  `async: false`: it drives the singleton `PerformanceMetrics`.
  """
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.TrafficQuery
  alias AlterneraProxy.Telemetry.PerformanceMetrics
  alias AlterneraProxy.Telemetry.PerformanceMetricSnapshot
  alias AlterneraProxy.Telemetry.PipelineMetricSnapshot

  @exchange [:alternera_proxy, :pipelines, :exchange]
  @written [:alternera_proxy, :pipelines, :execution, :written]
  @killed [:alternera_proxy, :pipelines, :step, :killed]
  @async [:alternera_proxy, :pipelines, :async]

  setup do
    PerformanceMetrics.enable()
    PerformanceMetrics.reset()
    on_exit(&PerformanceMetrics.disable/0)

    %{tenant: create_tenant(%{}), a: Ecto.UUID.generate(), b: Ecto.UUID.generate()}
  end

  defp exchange(tenant_id, times, pipelines) do
    {match, request, response, outbound} =
      case times do
        {match, request, response} -> {match, request, response, 0}
        {_match, _request, _response, _outbound} = four -> four
      end

    :telemetry.execute(
      @exchange,
      %{match_us: match, request_us: request, response_us: response, outbound_us: outbound},
      %{tenant_id: tenant_id, pipelines: pipelines}
    )
  end

  defp cost(id, request, response, failed? \\ false),
    do: %{id: id, request_us: request, response_us: response, failed?: failed?}

  defp written(tenant_id, pipeline_id),
    do:
      :telemetry.execute(@written, %{count: 1}, %{tenant_id: tenant_id, pipeline_id: pipeline_id})

  defp flush! do
    PerformanceMetrics.get_metrics()

    :sys.replace_state(PerformanceMetrics, fn state ->
      %{state | start_time: state.start_time - 1_100}
    end)

    assert {:ok, _count} = PerformanceMetrics.flush_to_db()
  end

  defp tenant_row(tenant_id) do
    assert [row] =
             PerformanceMetricSnapshot
             |> TrafficQuery.all_history("test assertion: the row this flush wrote")
             |> Ash.read!(authorize?: false, tenant: tenant_id)

    row
  end

  defp pipeline_rows(tenant_id) do
    PipelineMetricSnapshot
    |> Ash.read!(authorize?: false, tenant: tenant_id)
    |> Map.new(&{&1.pipeline_id, &1})
  end

  # A minute ahead, as `PerformanceMetricsV2Test` reads: the range reads
  # bound the UUIDv7 id, and after a burst of inserts (another file's) an id
  # can carry a time a little past the wall clock, which `to: now` drops.
  defp range,
    do: [from: DateTime.add(DateTime.utc_now(), -3_600), to: DateTime.add(DateTime.utc_now(), 60)]

  describe "a flush" do
    test "writes the tenant's pipeline columns and a row per pipeline", ctx do
      exchange(ctx.tenant.id, {10, 100, 1_000, 0}, [
        cost(ctx.a, 60, 700),
        cost(ctx.b, 20, 100, true)
      ])

      exchange(ctx.tenant.id, {30, 300, 3_000, 2_400}, [cost(ctx.a, 200, 2_000)])
      written(ctx.tenant.id, ctx.a)
      written(ctx.tenant.id, ctx.a)
      written(ctx.tenant.id, ctx.b)

      flush!()

      row = tenant_row(ctx.tenant.id)
      assert row.pipeline_exchanges == 2
      assert row.pipeline_match_avg == 20.0
      assert row.pipeline_request_avg == 200.0
      assert row.pipeline_response_avg == 2_000.0
      # Within request and response, weighted by every exchange, a call or not.
      assert row.pipeline_outbound_avg == 1_200.0
      assert row.pipeline_executions_written == 3
      # Nothing but pipelines ran: the request counters are untouched.
      assert row.total_requests == 0

      rows = pipeline_rows(ctx.tenant.id)

      assert %{matched: 2, failed: 0, executions_written: 2, request_avg: 130.0} = rows[ctx.a]
      assert rows[ctx.a].response_avg == 1_350.0
      assert rows[ctx.a].node == to_string(Node.self())

      assert %{matched: 1, failed: 1, executions_written: 1, request_avg: 20.0} = rows[ctx.b]
    end

    # The steps' work count beside their times: per tenant from the event's
    # measurement, per pipeline from its cost.
    test "keeps the steps' reductions per exchange, per tenant and per pipeline", ctx do
      for {total, a} <- [{1_000, 600}, {3_000, 3_000}] do
        :telemetry.execute(
          @exchange,
          %{match_us: 1, request_us: 2, response_us: 3, outbound_us: 0, reductions: total},
          %{
            tenant_id: ctx.tenant.id,
            pipelines: [Map.put(cost(ctx.a, 2, 3), :reductions, a)]
          }
        )
      end

      flush!()

      row = tenant_row(ctx.tenant.id)
      assert_in_delta row.pipeline_reductions_avg, 2_000.0, 1.0
      assert row.pipeline_reductions_p95 > 0

      assert_in_delta pipeline_rows(ctx.tenant.id)[ctx.a].reductions_avg, 1_800.0, 1.0

      assert [%{reductions_avg: avg, reductions_p95: p95}] =
               PerformanceMetrics.get_pipeline_metrics(ctx.tenant.id, range())

      assert_in_delta avg, 1_800.0, 1.0
      assert p95 > 0
    end

    test "records each pipeline's name as it is, nil for one already gone", ctx do
      pipeline = insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Checkout rewrite"})

      exchange(ctx.tenant.id, {1, 2, 3}, [cost(pipeline.id, 2, 3), cost(ctx.a, 1, 1)])
      flush!()

      rows = pipeline_rows(ctx.tenant.id)
      assert rows[pipeline.id].pipeline_name == "Checkout rewrite"
      assert rows[ctx.a].pipeline_name == nil
    end

    test "an exchange event without its times is logged and counts nothing", ctx do
      # The test env logs nothing (`level: :none`); this module's error is
      # the assertion.
      Logger.put_module_level(PerformanceMetrics, :error)
      on_exit(fn -> Logger.delete_module_level(PerformanceMetrics) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          :telemetry.execute(@exchange, %{match_us: 1}, %{
            tenant_id: ctx.tenant.id,
            pipelines: [cost(ctx.a, 1, 1)]
          })

          # A cost without `failed?` counts as not failed.
          exchange(ctx.tenant.id, {1, 2, 3}, [%{id: ctx.a, request_us: 2, response_us: 3}])
          flush!()
        end)

      assert log =~ "pipeline exchange event without its times"
      assert tenant_row(ctx.tenant.id).pipeline_exchanges == 1
      assert %{matched: 1, failed: 0} = pipeline_rows(ctx.tenant.id)[ctx.a]

      # The handler is still attached: the next event is counted.
      assert Enum.any?(
               :telemetry.list_handlers([:alternera_proxy, :pipelines, :exchange]),
               &(&1.id == "perf-metrics")
             )
    end

    test "counts a written row with no pipeline for the tenant alone", ctx do
      written(ctx.tenant.id, nil)
      flush!()

      assert tenant_row(ctx.tenant.id).pipeline_executions_written == 1
      assert pipeline_rows(ctx.tenant.id) == %{}
    end

    test "starts the next minute empty", ctx do
      exchange(ctx.tenant.id, {1, 2, 3}, [cost(ctx.a, 2, 3)])
      flush!()
      flush!()

      assert map_size(pipeline_rows(ctx.tenant.id)) == 1
      assert [%{matched: 1}] = PerformanceMetrics.get_pipeline_metrics(ctx.tenant.id, range())
    end
  end

  describe "the range read" do
    setup ctx do
      for {matched, request_avg, p95} <- [{90, 100.0, 150.0}, {10, 1_000.0, 1_500.0}] do
        PipelineMetricSnapshot
        |> Ash.Changeset.for_create(:create, %{
          pipeline_id: ctx.a,
          node: "node@a",
          snapshot_at: DateTime.utc_now(),
          interval_seconds: 60,
          matched: matched,
          failed: 1,
          executions_written: matched,
          request_avg: request_avg,
          request_p95: p95
        })
        |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
      end

      :ok
    end

    test "names a pipeline by the newest name its rows recorded", ctx do
      for name <- ["Old name", "New name"] do
        PipelineMetricSnapshot
        |> Ash.Changeset.for_create(:create, %{
          pipeline_id: ctx.b,
          pipeline_name: name,
          node: "node@a",
          snapshot_at: DateTime.utc_now(),
          matched: 1
        })
        |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
      end

      metrics =
        PerformanceMetrics.get_pipeline_metrics(
          ctx.tenant.id,
          range() ++ [include_current: false]
        )

      assert %{pipeline_name: "New name"} = Enum.find(metrics, &(&1.pipeline_id == ctx.b))
      # The seeded rows of `a` recorded none.
      assert %{pipeline_name: nil} = Enum.find(metrics, &(&1.pipeline_id == ctx.a))
    end

    test "folds a pipeline's minutes: weighted by matched, the worst minute's p95", ctx do
      assert [agg] =
               PerformanceMetrics.get_pipeline_metrics(
                 ctx.tenant.id,
                 range() ++ [include_current: false]
               )

      assert %{pipeline_id: pipeline_id, matched: 100, failed: 2, executions_written: 100} = agg
      assert pipeline_id == ctx.a
      # (100*90 + 1000*10)/100
      assert_in_delta agg.request_avg, 190.0, 0.01
      assert agg.request_p95 == 1_500.0
    end

    test "adds this node's live minute, most matched first", ctx do
      for _ <- 1..200, do: exchange(ctx.tenant.id, {1, 1, 1}, [cost(ctx.b, 1, 1)])

      assert [%{pipeline_id: first, matched: 200}, %{pipeline_id: second, matched: 100}] =
               PerformanceMetrics.get_pipeline_metrics(ctx.tenant.id, range())

      assert {first, second} == {ctx.b, ctx.a}
    end

    test "narrows to a node, and another node's leaves the live minute out", ctx do
      exchange(ctx.tenant.id, {1, 1, 1}, [cost(ctx.b, 1, 1)])

      assert [%{pipeline_id: pipeline_id}] =
               PerformanceMetrics.get_pipeline_metrics(ctx.tenant.id, range() ++ [node: "node@a"])

      assert pipeline_id == ctx.a

      assert PerformanceMetrics.get_pipeline_metrics(ctx.tenant.id, range() ++ [node: "x@y"]) ==
               []
    end
  end

  describe "async counts" do
    defp async(tenant_id, pipeline_id, outcome),
      do:
        :telemetry.execute(@async, %{count: 1}, %{
          tenant_id: tenant_id,
          pipeline_id: pipeline_id,
          outcome: outcome
        })

    test "a flush writes each pipeline's runs started, refused and skipped", ctx do
      async(ctx.tenant.id, ctx.a, :started)
      async(ctx.tenant.id, ctx.a, :started)
      async(ctx.tenant.id, ctx.a, :refused)
      async(ctx.tenant.id, ctx.b, :skipped)
      # No pipeline, no tenant or an outcome it does not know: not counted.
      async(ctx.tenant.id, nil, :started)
      async(nil, ctx.a, :started)
      async(ctx.tenant.id, ctx.a, :other)

      flush!()

      rows = pipeline_rows(ctx.tenant.id)

      assert %{async_started: 2, async_refused: 1, async_skipped: 0} = rows[ctx.a]
      assert %{async_started: 0, async_refused: 0, async_skipped: 1, matched: 0} = rows[ctx.b]
    end

    test "a range read sums them with the live minute, and their sum as async_full", ctx do
      async(ctx.tenant.id, ctx.a, :started)
      async(ctx.tenant.id, ctx.a, :skipped)
      flush!()
      async(ctx.tenant.id, ctx.a, :refused)

      assert [%{async_started: 1, async_refused: 1, async_skipped: 1, async_full: 2}] =
               PerformanceMetrics.get_pipeline_metrics(ctx.tenant.id, range())
    end

    test "an inline scope's run counts apart: a failed one as async_failed, never as matched",
         ctx do
      run = &Map.put(cost(ctx.a, 50, 0, &1), :async?, true)

      exchange(ctx.tenant.id, {1, 50, 0}, [run.(true)])
      exchange(ctx.tenant.id, {1, 50, 0}, [run.(false)])
      exchange(ctx.tenant.id, {1, 10, 0}, [cost(ctx.a, 10, 0, true)])
      flush!()

      assert %{async_failed: 1, matched: 1, failed: 1} = pipeline_rows(ctx.tenant.id)[ctx.a]

      assert [%{async_failed: 1, matched: 1, failed: 1, request_p95: p95}] =
               PerformanceMetrics.get_pipeline_metrics(ctx.tenant.id, range())

      # The runs' step time is not the requests'.
      assert p95 < 50

      # The pipeline's expanded row reads the same count for its day.
      assert %{async_failed: 1, matched: 1} =
               PerformanceMetrics.get_pipeline_activity(ctx.tenant.id, ctx.a,
                 from: DateTime.add(DateTime.utc_now(), -3_600)
               )
    end
  end

  describe "step timeouts" do
    defp killed(tenant_id, pipeline_id, step_id, phase) do
      :telemetry.execute(@killed, %{count: 1}, %{
        tenant_id: tenant_id,
        pipeline_id: pipeline_id,
        step_id: step_id,
        plugin: "validate",
        phase: phase
      })
    end

    defp timed_out(id, step_id, phase),
      do:
        Map.put(cost(id, 1, 1, true), :timeouts, [
          %{step_id: step_id, plugin: "script", phase: phase}
        ])

    test "a flush writes each pipeline's steps past their timeouts, killed or stopped", ctx do
      exchange(ctx.tenant.id, {1, 1, 1}, [timed_out(ctx.a, "slow-script", :request)])
      exchange(ctx.tenant.id, {1, 1, 1}, [timed_out(ctx.a, "slow-script", :request)])
      killed(ctx.tenant.id, ctx.a, "check-body", :response_body)
      # A pipeline whose only trace is a kill: its outcomes went with the
      # killed process, so it matched nothing, and still gets its row.
      killed(ctx.tenant.id, ctx.b, "check-body", :request)
      # No pipeline, or no tenant: nothing to count it under.
      :telemetry.execute(@killed, %{count: 1}, %{tenant_id: ctx.tenant.id, pipeline_id: nil})
      :telemetry.execute(@killed, %{count: 1}, %{tenant_id: nil, pipeline_id: ctx.a})

      flush!()

      rows = pipeline_rows(ctx.tenant.id)
      assert map_size(rows) == 2

      assert Enum.sort_by(rows[ctx.a].step_timeouts, & &1["stopped_by"]) == [
               %{
                 "step_id" => "check-body",
                 "plugin" => "validate",
                 "phase" => "response_body",
                 "stopped_by" => "killed",
                 "count" => 1
               },
               %{
                 "step_id" => "slow-script",
                 "plugin" => "script",
                 "phase" => "request",
                 "stopped_by" => "stopped",
                 "count" => 2
               }
             ]

      assert %{matched: 0, step_timeouts: [%{"stopped_by" => "killed", "count" => 1}]} =
               rows[ctx.b]
    end

    test "a range read sums them per step with the live minute, most first", ctx do
      PipelineMetricSnapshot
      |> Ash.Changeset.for_create(:create, %{
        pipeline_id: ctx.a,
        node: "node@a",
        snapshot_at: DateTime.utc_now(),
        matched: 3,
        step_timeouts: [
          %{
            "step_id" => "check-body",
            "plugin" => "validate",
            "phase" => "request",
            "stopped_by" => "killed",
            "count" => 2
          }
        ]
      })
      |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

      killed(ctx.tenant.id, ctx.a, "check-body", :request)
      exchange(ctx.tenant.id, {1, 1, 1}, [timed_out(ctx.a, "slow-script", :response)])

      assert [agg] = PerformanceMetrics.get_pipeline_metrics(ctx.tenant.id, range())

      assert %{timeouts: 4, timeouts_killed: 3, timeouts_stopped: 1} = agg

      assert agg.step_timeouts == [
               %{
                 step_id: "check-body",
                 plugin: "validate",
                 phase: "request",
                 stopped_by: "killed",
                 count: 3
               },
               %{
                 step_id: "slow-script",
                 plugin: "script",
                 phase: "response",
                 stopped_by: "stopped",
                 count: 1
               }
             ]
    end

    test "a row written before step timeouts were counted reads none", ctx do
      PipelineMetricSnapshot
      |> Ash.Changeset.for_create(:create, %{
        pipeline_id: ctx.a,
        node: "node@a",
        snapshot_at: DateTime.utc_now(),
        matched: 1
      })
      |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

      assert [%{timeouts: 0, timeouts_killed: 0, timeouts_stopped: 0, step_timeouts: []}] =
               PerformanceMetrics.get_pipeline_metrics(
                 ctx.tenant.id,
                 range() ++ [include_current: false]
               )
    end
  end

  test "the tenant aggregate weights the pipeline series by pipeline exchanges", ctx do
    for {exchanges, match_avg, worst} <- [{90, 10.0, 20.0}, {10, 100.0, 200.0}] do
      PerformanceMetricSnapshot
      |> Ash.Changeset.for_create(:create, %{
        snapshot_at: DateTime.utc_now(),
        interval_seconds: 60,
        total_requests: 1_000,
        pipeline_exchanges: exchanges,
        pipeline_match_avg: match_avg,
        pipeline_match_p95: worst
      })
      |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
    end

    agg =
      PerformanceMetrics.get_metrics_for_tenant(
        ctx.tenant.id,
        range() ++ [include_current: false]
      )

    assert agg.pipeline_exchanges == 100
    # (10*90 + 100*10)/100: by the exchanges a pipeline applied to, not by requests
    assert_in_delta agg.pipeline_match_avg, 19.0, 0.01
    assert agg.pipeline_match_p95_worst == 200.0
  end

  # The expanded row on /pipelines: one pipeline's last day, per hour.
  describe "one pipeline's activity" do
    test "sums its flushed and live minutes into hourly buckets, and only its own", ctx do
      exchange(ctx.tenant.id, {1, 100, 1_000}, [cost(ctx.a, 50, 500), cost(ctx.b, 10, 10)])
      exchange(ctx.tenant.id, {1, 100, 1_000}, [cost(ctx.a, 70, 900, true)])
      flush!()

      # A live minute, not yet flushed.
      exchange(ctx.tenant.id, {1, 100, 1_000}, [cost(ctx.a, 20, 200)])

      from = DateTime.add(DateTime.utc_now(), -23 * 3_600)
      activity = PerformanceMetrics.get_pipeline_activity(ctx.tenant.id, ctx.a, from: from)

      assert %{matched: 3, failed: 1} = activity
      assert activity.request_p95 > 0
      assert length(activity.buckets) == 24
      assert Enum.sum(Enum.map(activity.buckets, & &1.matched)) == 3
      assert Enum.sum(Enum.map(activity.buckets, & &1.failed)) == 1
      # The flush backdates its minute (`flush!/0`), so the flushed two may
      # land an hour earlier; the live one is in the newest bucket.
      assert List.last(activity.buckets).matched >= 1

      assert %{matched: 1, failed: 0} =
               PerformanceMetrics.get_pipeline_activity(ctx.tenant.id, ctx.b, from: from)
    end

    test "counts a minute begun before the window in the first bucket", ctx do
      exchange(ctx.tenant.id, {1, 100, 1_000}, [cost(ctx.a, 50, 500)])
      # `flush!/0` backdates the minute's start by about 18 minutes.
      flush!()

      from = DateTime.add(DateTime.utc_now(), -60)
      activity = PerformanceMetrics.get_pipeline_activity(ctx.tenant.id, ctx.a, from: from)

      assert activity.matched == 1
      assert Enum.sum(Enum.map(activity.buckets, & &1.matched)) == 1
    end

    test "is :disabled while collection is off", ctx do
      PerformanceMetrics.disable()

      assert :disabled ==
               PerformanceMetrics.get_pipeline_activity(ctx.tenant.id, ctx.a,
                 from: DateTime.add(DateTime.utc_now(), -3_600)
               )
    end
  end
end
