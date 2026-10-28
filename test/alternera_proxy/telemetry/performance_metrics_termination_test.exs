defmodule AlterneraProxy.Telemetry.PerformanceMetricsTerminationTest do
  @moduledoc """
  Feature 038 (FR-009) on the live Metrics tab aggregator: the hot-path
  `total_request` event now carries `completed?`. A terminated exchange is
  still a request (count, protocol split, status counters, rps) but its
  duration is NOT a latency sample — a burst of client cancels must not read
  as an upstream slowdown. Events without the key (legacy emitters) count as
  delivered.
  """
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.TrafficQuery
  alias AlterneraProxy.Telemetry.PerformanceMetrics
  alias AlterneraProxy.Telemetry.PerformanceMetricSnapshot

  @total_request [:alternera_proxy, :hot_path, :total_request]

  setup do
    PerformanceMetrics.enable()
    PerformanceMetrics.reset()
    on_exit(&PerformanceMetrics.disable/0)
    %{tenant: create_tenant(%{})}
  end

  defp request(tenant_id, duration, extra_meta) do
    :telemetry.execute(
      @total_request,
      %{duration: duration},
      Map.merge(%{tenant_id: tenant_id, protocol: :http1, status_class: :s2xx}, extra_meta)
    )
  end

  defp flush! do
    # The handler `send`s to the GenServer; a call drains the mailbox first.
    PerformanceMetrics.get_metrics()

    :sys.replace_state(PerformanceMetrics, fn state ->
      %{state | start_time: state.start_time - 1_100}
    end)

    assert {:ok, _count} = PerformanceMetrics.flush_to_db()
  end

  defp only_tenant_row(tenant_id) do
    rows =
      PerformanceMetricSnapshot
      |> TrafficQuery.all_history("test assertion: every row this flush wrote")
      |> Ash.read!(authorize?: false, tenant: tenant_id)

    assert [row] = rows
    row
  end

  test "aborted exchanges are counted but not sampled", %{tenant: tenant} do
    request(tenant.id, 100_000, %{completed?: true})
    # 40 s until a head nobody waited for.
    request(tenant.id, 40_000_000, %{completed?: false, status_class: :none})
    # A legacy emitter without the key.
    request(tenant.id, 300_000, %{})

    flush!()
    row = only_tenant_row(tenant.id)

    assert row.total_requests == 3
    assert row.http1_requests == 3
    assert row.responses_2xx == 2
    assert row.latency_samples == 2
    assert row.latency_max == 300_000.0
  end
end
