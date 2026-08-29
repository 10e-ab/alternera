defmodule ReactiveProxy.Telemetry.PerformanceMetricsPersistenceTest do
  @moduledoc """
  Regression: locks the Phase-1 ↔ persistence link.

  Snapshot-writing in `PerformanceMetrics.do_flush_to_db/3` keys ENTIRELY
  off `total_request` — `get_unique_tenant_ids/1` only scans
  `metrics.total_request` to decide which tenants get a DB snapshot. The
  streaming path (now the default) emitted no `total_request`, so no
  tenant was ever "with data", no snapshots were written, and historical
  time-range queries came back empty (the "metrics lost when I change the
  time range" symptom).

  This test pins the chain that fix relies on:
    total_request telemetry → in-memory aggregation → flush → DB snapshot
    → readable for a historical range (DB-only, no in-memory).

  `async: false` so the Repo sandbox is in shared mode (see
  `DataCase.setup_sandbox/1`) — the singleton `PerformanceMetrics`
  GenServer's snapshot write then lands in this test's transaction.
  """
  use ReactiveProxy.DataCase, async: false
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Telemetry.PerformanceMetrics

  @total_request [:reactive_proxy, :hot_path, :total_request]

  setup do
    PerformanceMetrics.enable()
    PerformanceMetrics.reset()

    # `PerformanceMetrics` is a global GenServer, not sandboxed: left enabled it
    # keeps sampling the accept workers every 500ms for the rest of the suite,
    # and that sample is a call into whatever holds the AcceptWorkerSupervisor
    # name. It killed the readiness probe test's stand-in supervisor. Disabled
    # is the default, so hand it back that way.
    on_exit(&PerformanceMetrics.disable/0)

    %{tenant: create_tenant(%{})}
  end

  defp emit_total_request(tenant_id, protocol) do
    :telemetry.execute(@total_request, %{duration: 1234}, %{
      tenant_id: tenant_id,
      protocol: protocol
    })

    # The telemetry handler `send`s to the GenServer asynchronously; a
    # synchronous call afterwards guarantees that message is processed
    # first (mailbox is FIFO).
    PerformanceMetrics.get_metrics()
    :ok
  end

  defp range, do: [from: minutes_ago(60), to: minutes_ago(-1)]

  defp minutes_ago(n), do: DateTime.add(DateTime.utc_now(), -n * 60, :second)

  test "total_request telemetry is aggregated per tenant (in-memory)", %{tenant: tenant} do
    emit_total_request(tenant.id, :http1)

    aggregated =
      PerformanceMetrics.get_metrics_for_tenant(
        tenant.id,
        range() ++ [include_current: true]
      )

    assert aggregated.total_requests >= 1
  end

  test "protocol split counts come from the inbound total_request tag (total == h1 + h2)",
       %{tenant: tenant} do
    # Regression: the HTTP/1.1 / HTTP/2 count tiles used to read the legacy
    # outbound `[:pool, :request]` metric, which the streaming path doesn't
    # emit — so they stuck at 0 while Total Requests was non-zero. They now
    # source from the `total_request` `:protocol` tag.
    emit_total_request(tenant.id, :http1)
    emit_total_request(tenant.id, :http2)

    aggregated =
      PerformanceMetrics.get_metrics_for_tenant(
        tenant.id,
        range() ++ [include_current: true]
      )

    assert aggregated.http1_requests >= 1
    assert aggregated.http2_requests >= 1
    assert aggregated.total_requests == aggregated.http1_requests + aggregated.http2_requests
  end

  test "total_request data → tenant snapshotted → readable for a historical range (DB-only)",
       %{tenant: tenant} do
    emit_total_request(tenant.id, :http2)

    # `do_flush_to_db` skips intervals < 1s (production flushes every 60s, so
    # this guard never bites there). Rather than sleep 1.1s of real dead time,
    # age the singleton's `start_time` so the elapsed interval clears the 1s
    # floor deterministically — same code path, no wall-clock wait. The flush
    # still only snapshots tenants found by `get_unique_tenant_ids/1`, which
    # scans `total_request` — a non-zero count proves that coupling.
    :sys.replace_state(PerformanceMetrics, fn state ->
      %{state | start_time: state.start_time - 1_100}
    end)

    assert {:ok, count} = PerformanceMetrics.flush_to_db()
    assert count >= 1

    # include_current: false reads ONLY persisted snapshots — the exact
    # path that was empty before Phase 1 (no snapshots written), i.e. the
    # "metrics lost when I change the time range" symptom.
    aggregated =
      PerformanceMetrics.get_metrics_for_tenant(
        tenant.id,
        range() ++ [include_current: false]
      )

    assert aggregated.total_requests >= 1
  end

  @h2_acquire [:reactive_proxy, :streaming, :h2_holder, :acquire]

  test "h2 holder acquire telemetry feeds the HTTP/2 Connection Acquire tile (successes only)",
       %{tenant: tenant} do
    # `merge_aggregated_metrics/2` reports an all-zero map for a tenant with no
    # `total_request` samples; every real H2 exchange emits one, so do the same.
    emit_total_request(tenant.id, :http2)

    meta = %{tenant_id: tenant.id, host: "h2.example", port: 443, scheme: :https}
    :telemetry.execute(@h2_acquire, %{duration: 4_000}, Map.put(meta, :result, :ok))
    :telemetry.execute(@h2_acquire, %{duration: 9_000_000}, Map.put(meta, :result, :error))
    PerformanceMetrics.get_metrics()

    aggregated =
      PerformanceMetrics.get_metrics_for_tenant(
        tenant.id,
        range() ++ [include_current: true]
      )

    # The failed acquire (a full connect-timeout wait) must not pollute the
    # latency figures, exactly like the H1 pool-checkout tile.
    # Feature 033 renamed these to match the `checkout_*` convention on the
    # v2 snapshot (`h2_acquire_latency_*` -> `h2_acquire_*`).
    assert aggregated.h2_acquire_samples == 1
    assert aggregated.h2_acquire_max == 4_000
    assert aggregated.h2_acquire_avg == 4_000
  end
end
