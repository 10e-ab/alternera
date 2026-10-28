defmodule AlterneraProxy.Telemetry.PerformanceMetricsPersistenceTest do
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
  use AlterneraProxy.DataCase, async: false
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.StreamBudget
  alias AlterneraProxy.Proxy.TrafficQuery
  alias AlterneraProxy.Telemetry.PerformanceMetrics
  alias AlterneraProxy.Telemetry.PerformanceMetricSnapshot
  alias AlterneraProxy.Telemetry.SystemMetricSnapshot

  @total_request [:alternera_proxy, :hot_path, :total_request]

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

  @h2_acquire [:alternera_proxy, :streaming, :h2_holder, :acquire]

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

  # ── Feature 035 (contracts/sampling_behavior.md S6, S7, S8) ───────────

  describe "row provenance (S8)" do
    test "every tenant row records the node that wrote it", %{tenant: tenant} do
      emit_total_request(tenant.id, :http1)
      flush!()

      assert [row] = tenant_rows(tenant.id)
      assert row.node == to_string(Node.self())
    end

    test "the system row keeps recording its node too" do
      flush!()

      assert List.last(system_rows()).node == to_string(Node.self())
    end
  end

  describe "reductions and requests are per-interval counts" do
    test "the system row carries the window's reductions and every tenant's requests",
         %{tenant: tenant} do
      other = create_tenant(%{})
      emit_total_request(tenant.id, :http1)
      emit_total_request(tenant.id, :http1)
      emit_total_request(other.id, :http2)

      :sys.replace_state(PerformanceMetrics, fn state ->
        put_in(state.metrics.system.reductions, 12_345)
      end)

      flush!()

      row = List.last(system_rows())
      assert row.requests == 3
      # The 500ms tick may add its own delta between the replace and the flush.
      assert row.reductions >= 12_345
    end

    test "a reset drops the baseline, so the gap is never charged to a window" do
      # A stale baseline of 1 would charge the node's whole boot history to
      # the next window.
      :sys.replace_state(PerformanceMetrics, fn state -> %{state | reductions_prev: 1} end)
      PerformanceMetrics.reset()

      state = :sys.get_state(PerformanceMetrics)

      # Either no tick has run since the reset, or the one that did only laid
      # down the baseline and charged nothing.
      assert state.reductions_prev == nil or state.metrics.system.reductions == 0
    end
  end

  describe "unsampled minimums are nil, not zero (S6)" do
    test "a tenant minute with traffic but no budget samples", %{tenant: tenant} do
      emit_total_request(tenant.id, :http1)
      flush!()

      assert [row] = tenant_rows(tenant.id)
      # 0 here would read as "this tenant's stream budget was exhausted".
      assert is_nil(row.stream_budget_min)
      assert row.stream_budget_active_max == 0
    end
  end

  describe "stream-budget reclaims are a per-interval delta (S7)" do
    test "each flush reports only what was reclaimed inside that interval", %{tenant: tenant} do
      emit_total_request(tenant.id, :http1)
      flush!()

      bump_reclaimed(3)
      emit_total_request(tenant.id, :http1)
      flush!()

      assert List.last(system_rows()).stream_budget_reclaimed == 3

      # Nothing new reclaimed — the since-boot total is still 3, but this
      # interval saw none of it.
      emit_total_request(tenant.id, :http1)
      flush!()

      assert List.last(system_rows()).stream_budget_reclaimed == 0
    end

    test "a restarted aggregator does not re-report the whole boot history" do
      bump_reclaimed(17)
      total = StreamBudget.total_reclaimed()

      restart_aggregator!()

      # init/1 seeds the tracker from the LIVE counter; seeding it with 0
      # would make the first flush after every restart claim the entire
      # since-boot history happened in one minute.
      assert :sys.get_state(PerformanceMetrics).last_reclaimed == total

      flush!()
      assert List.last(system_rows()).stream_budget_reclaimed == 0
    end
  end

  # ── 035 harness ───────────────────────────────────────────────────────

  defp flush!(age_ms \\ 1_100) do
    PerformanceMetrics.get_metrics()

    :sys.replace_state(PerformanceMetrics, fn state ->
      %{state | start_time: state.start_time - age_ms}
    end)

    assert {:ok, _count} = PerformanceMetrics.flush_to_db()
  end

  defp tenant_rows(tenant_id) do
    PerformanceMetricSnapshot
    |> TrafficQuery.all_history("test assertion: every row this flush wrote")
    |> Ash.read!(authorize?: false, tenant: tenant_id)
  end

  defp system_rows, do: Ash.read!(SystemMetricSnapshot, authorize?: false)

  defp bump_reclaimed(count) do
    key = {StreamBudget, :reclaimed_counter}

    ref =
      case :persistent_term.get(key, nil) do
        nil ->
          fresh = :counters.new(1, [])
          :persistent_term.put(key, fresh)
          on_exit(fn -> :persistent_term.erase(key) end)
          fresh

        existing ->
          existing
      end

    :counters.add(ref, 1, count)
  end

  # Exactly ONE stop per file: repeated bounces trip the supervisor's restart
  # intensity and tear the whole application down mid-suite.
  defp restart_aggregator! do
    pid = Process.whereis(PerformanceMetrics)
    ref = Process.monitor(pid)
    GenServer.stop(PerformanceMetrics)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2_000

    wait_for_restart(pid, 50)
    PerformanceMetrics.enable()
  end

  defp wait_for_restart(_old_pid, 0), do: flunk("PerformanceMetrics did not restart")

  defp wait_for_restart(old_pid, attempts) do
    case Process.whereis(PerformanceMetrics) do
      nil -> retry_restart(old_pid, attempts)
      ^old_pid -> retry_restart(old_pid, attempts)
      _new_pid -> :ok
    end
  end

  defp retry_restart(old_pid, attempts) do
    Process.sleep(20)
    wait_for_restart(old_pid, attempts - 1)
  end
end
