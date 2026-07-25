defmodule ReactiveProxy.Proxy.StreamBudgetTest do
  use ExUnit.Case, async: true

  import ReactiveProxy.TestHelpers, only: [assert_eventually: 2]

  alias ReactiveProxy.Proxy.StreamBudget

  # ETS table names (must match module internals)
  @stream_counts_table :stream_budget_counts
  @stream_config_table :stream_budget_config
  @stream_grace_table :stream_budget_grace

  # Generates a unique tenant ID for test isolation
  defp unique_tenant_id, do: Ecto.UUID.generate()

  # Clean up ETS entries for a tenant after test
  defp cleanup_tenant(tenant_id) do
    try do
      :ets.delete(@stream_counts_table, tenant_id)
    rescue
      ArgumentError -> :ok
    end

    try do
      :ets.delete(@stream_config_table, tenant_id)
    rescue
      ArgumentError -> :ok
    end
  end

  describe "claim_stream/1" do
    test "nil tenant_id always returns :ok" do
      assert :ok = StreamBudget.claim_stream(nil)
    end

    test "approves claims within budget" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      assert :ok = StreamBudget.claim_stream(tenant_id)
      assert :ok = StreamBudget.claim_stream(tenant_id)
      assert :ok = StreamBudget.claim_stream(tenant_id)

      {active, _budget} = StreamBudget.get_budget(tenant_id)
      assert active == 3
    end

    test "rejects claims when budget exhausted" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      # Set a very small budget via ETS
      :ets.insert(@stream_config_table, {tenant_id, 2})

      assert :ok = StreamBudget.claim_stream(tenant_id)
      assert :ok = StreamBudget.claim_stream(tenant_id)
      assert {:error, :budget_exhausted} = StreamBudget.claim_stream(tenant_id)
    end

    test "rolls back count on exhaustion" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      # Set budget to 1
      :ets.insert(@stream_config_table, {tenant_id, 1})

      assert :ok = StreamBudget.claim_stream(tenant_id)
      assert {:error, :budget_exhausted} = StreamBudget.claim_stream(tenant_id)

      # Count should still be 1 (rolled back), not 2
      {active, _budget} = StreamBudget.get_budget(tenant_id)
      assert active == 1
    end

    test "emits telemetry on exhaustion" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:reactive_proxy, :stream_budget, :exhausted]
        ])

      # Set budget to 1
      :ets.insert(@stream_config_table, {tenant_id, 1})
      assert :ok = StreamBudget.claim_stream(tenant_id)
      assert {:error, :budget_exhausted} = StreamBudget.claim_stream(tenant_id)

      assert_receive {[:reactive_proxy, :stream_budget, :exhausted], ^ref, %{count: 1},
                      %{tenant_id: ^tenant_id, active: 1, budget: 1}}

      :telemetry.detach({[:reactive_proxy, :stream_budget, :exhausted], ref})
    end

    # Claim once each from `count` concurrent processes that stay PARKED
    # (still alive) afterwards — the claimant janitor releases a dead
    # process's claims, so claimants must outlive the assertions. Returns
    # {results, park_pids}; send each pid :done to let it exit (the janitor
    # then reclaims its claim, which is fine post-assertion).
    defp concurrent_parked_claims(tenant_id, count) do
      parent = self()

      pids =
        for _ <- 1..count do
          spawn(fn ->
            result = StreamBudget.claim_stream(tenant_id)
            send(parent, {:claim_result, self(), result})

            receive do
              :done -> :ok
            end
          end)
        end

      results =
        for _ <- 1..count do
          receive do
            {:claim_result, _pid, result} -> result
          after
            1_000 -> :timeout
          end
        end

      {results, pids}
    end

    test "concurrent claims are atomic" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      # Set a budget that can hold all claims
      n = 50
      :ets.insert(@stream_config_table, {tenant_id, n})

      {results, pids} = concurrent_parked_claims(tenant_id, n)

      # All should succeed
      assert Enum.all?(results, &(&1 == :ok))

      {active, _budget} = StreamBudget.get_budget(tenant_id)
      assert active == n

      Enum.each(pids, &send(&1, :done))
    end

    test "concurrent claims respect budget limit" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      budget = 10
      attempts = 30
      :ets.insert(@stream_config_table, {tenant_id, budget})

      {results, pids} = concurrent_parked_claims(tenant_id, attempts)

      ok_count = Enum.count(results, &(&1 == :ok))
      error_count = Enum.count(results, &(&1 == {:error, :budget_exhausted}))

      assert ok_count == budget
      assert error_count == attempts - budget

      {active, _} = StreamBudget.get_budget(tenant_id)
      assert active == budget

      Enum.each(pids, &send(&1, :done))
    end
  end

  describe "release_stream/1" do
    test "nil tenant_id returns :ok" do
      assert :ok = StreamBudget.release_stream(nil)
    end

    test "decrements active count" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      assert :ok = StreamBudget.claim_stream(tenant_id)
      assert :ok = StreamBudget.claim_stream(tenant_id)

      {active, _} = StreamBudget.get_budget(tenant_id)
      assert active == 2

      :ok = StreamBudget.release_stream(tenant_id)

      {active, _} = StreamBudget.get_budget(tenant_id)
      assert active == 1
    end

    test "floors at zero (release without prior claim)" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      # Release without claiming — should not go negative
      :ok = StreamBudget.release_stream(tenant_id)
      :ok = StreamBudget.release_stream(tenant_id)

      {active, _} = StreamBudget.get_budget(tenant_id)
      assert active == 0
    end

    test "concurrent claim and release returns to zero" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      n = 50

      # Claim n streams
      for _ <- 1..n, do: StreamBudget.claim_stream(tenant_id)

      {active, _} = StreamBudget.get_budget(tenant_id)
      assert active == n

      # Release all concurrently
      tasks =
        for _ <- 1..n do
          Task.async(fn -> StreamBudget.release_stream(tenant_id) end)
        end

      Task.await_many(tasks)

      {active, _} = StreamBudget.get_budget(tenant_id)
      assert active == 0
    end
  end

  describe "get_budget/1" do
    test "returns {0, initial} for new tenant" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      {active, budget} = StreamBudget.get_budget(tenant_id)
      assert active == 0
      assert budget == StreamBudget.initial_budget()
    end

    test "reflects active count after claims" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      StreamBudget.claim_stream(tenant_id)
      StreamBudget.claim_stream(tenant_id)

      {active, budget} = StreamBudget.get_budget(tenant_id)
      assert active == 2
      assert budget == StreamBudget.initial_budget()
    end
  end

  describe "report_timeout/1 (AIMD decrease)" do
    test "nil returns :ok" do
      assert :ok = StreamBudget.report_timeout(nil)
    end

    test "halves budget on timeout" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      # Initialize the tenant by claiming (sets budget to initial)
      StreamBudget.claim_stream(tenant_id)
      {_active, initial_budget} = StreamBudget.get_budget(tenant_id)

      # Report timeout — cast is async, so use assert_eventually
      StreamBudget.report_timeout(tenant_id)

      assert_eventually(
        fn ->
          {_active, budget} = StreamBudget.get_budget(tenant_id)
          assert budget == div(initial_budget, 2)
        end,
        timeout: 200
      )
    end

    test "floors at configured min" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      config = StreamBudget.get_config()
      min_budget = config.min

      # Set budget to just above min so halving will hit the floor. The
      # nonzero active count keeps the tick's idle-tenant sweep from deleting
      # (and thereby re-initializing) the budget mid-assertion.
      :ets.insert(@stream_config_table, {tenant_id, min_budget + 10})
      :ets.insert(@stream_counts_table, {tenant_id, 1})

      StreamBudget.report_timeout(tenant_id)

      assert_eventually(
        fn ->
          {_active, budget} = StreamBudget.get_budget(tenant_id)
          assert budget == min_budget
        end,
        timeout: 200
      )
    end

    test "debounces within tick period" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      # Set initial budget to 1000. The nonzero active count keeps the tick's
      # idle-tenant sweep from deleting the budget mid-test.
      :ets.insert(@stream_config_table, {tenant_id, 1000})
      :ets.insert(@stream_counts_table, {tenant_id, 1})

      # First timeout should halve to 500
      StreamBudget.report_timeout(tenant_id)

      assert_eventually(
        fn ->
          {_active, budget} = StreamBudget.get_budget(tenant_id)
          assert budget == 500
        end,
        timeout: 200
      )

      # Second timeout within same tick should be debounced (stays at 500)
      StreamBudget.report_timeout(tenant_id)
      # :sys.get_state/1 flushes the global StreamBudget mailbox — all casts queued
      # before this call are processed before it returns. StreamBudget is a global
      # singleton (no per-test isolation), so casts from other concurrent tests may
      # also be flushed. That is fine: the ETS read below is scoped to this test's
      # unique tenant_id, so other tests' state cannot affect the assertion.
      :sys.get_state(StreamBudget)

      {_active, budget} = StreamBudget.get_budget(tenant_id)
      assert budget == 500
    end

    test "emits telemetry on decrease" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:reactive_proxy, :stream_budget, :decrease]
        ])

      :ets.insert(@stream_config_table, {tenant_id, 800})

      StreamBudget.report_timeout(tenant_id)

      assert_receive {[:reactive_proxy, :stream_budget, :decrease], ^ref,
                      %{old_budget: 800, new_budget: 400},
                      %{tenant_id: ^tenant_id, reason: :timeout}},
                     200

      :telemetry.detach({[:reactive_proxy, :stream_budget, :decrease], ref})
    end
  end

  describe "report_outbound_pressure/1 (gentle decrease)" do
    test "nil returns :ok" do
      assert :ok = StreamBudget.report_outbound_pressure(nil)
    end

    test "reduces budget by 20%" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      :ets.insert(@stream_config_table, {tenant_id, 1000})
      # Keep utilization >= the AIMD threshold (0.8 at budget 1000) — otherwise
      # a :tick landing mid-assert either deletes the zero-active tenant's
      # entry or additively grows the budget past 800, and the exact == 800
      # assertion can never hold again (this was a real flake under full-suite
      # load; same defense as the debounce test below).
      :ets.insert(@stream_counts_table, {tenant_id, 800})

      StreamBudget.report_outbound_pressure(tenant_id)

      assert_eventually(
        fn ->
          {_active, budget} = StreamBudget.get_budget(tenant_id)
          # 1000 - div(1000, 5) = 1000 - 200 = 800
          assert budget == 800
        end,
        timeout: 1_000
      )
    end

    test "emits telemetry on decrease" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:reactive_proxy, :stream_budget, :decrease]
        ])

      :ets.insert(@stream_config_table, {tenant_id, 500})

      StreamBudget.report_outbound_pressure(tenant_id)

      assert_receive {[:reactive_proxy, :stream_budget, :decrease], ^ref,
                      %{old_budget: 500, new_budget: 400},
                      %{tenant_id: ^tenant_id, reason: :outbound_pressure}},
                     200

      :telemetry.detach({[:reactive_proxy, :stream_budget, :decrease], ref})
    end

    test "independent debounce from timeout (both can fire in same window)" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      :ets.insert(@stream_config_table, {tenant_id, 1000})
      # Keep utilization >= the AIMD threshold (0.8 at budget 1000) across both
      # assertion windows — otherwise a :tick landing mid-test deletes the
      # zero-active tenant's entry (budget re-initializes to config.initial) or
      # additively grows it, and the exact 500/400 assertions can never hold.
      :ets.insert(@stream_counts_table, {tenant_id, 800})

      # Fire timeout first — halves to 500
      StreamBudget.report_timeout(tenant_id)

      assert_eventually(
        fn ->
          {_active, budget} = StreamBudget.get_budget(tenant_id)
          assert budget == 500
        end,
        timeout: 200
      )

      # Fire pressure — should also fire (independent debounce), 500 - div(500,5) = 400
      StreamBudget.report_outbound_pressure(tenant_id)

      assert_eventually(
        fn ->
          {_active, budget} = StreamBudget.get_budget(tenant_id)
          assert budget == 400
        end,
        timeout: 200
      )
    end
  end

  describe "get_effective_timeout/2" do
    test "nil tenant returns base_timeout unchanged" do
      assert StreamBudget.get_effective_timeout(nil, 30_000) == 30_000
    end

    test "no pressure returns base_timeout" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      # Budget at initial, 0 active — no pressure
      assert StreamBudget.get_effective_timeout(tenant_id, 30_000) == 30_000
    end

    test ">=90% utilization caps at 5s" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      # Set budget to 10, claim 9 streams (90% utilization)
      :ets.insert(@stream_config_table, {tenant_id, 10})
      :ets.insert(@stream_counts_table, {tenant_id, 9})

      assert StreamBudget.get_effective_timeout(tenant_id, 30_000) == 5_000
    end

    test ">=70% utilization caps at 10s" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      # Set budget to 10, claim 7 streams (70% utilization)
      :ets.insert(@stream_config_table, {tenant_id, 10})
      :ets.insert(@stream_counts_table, {tenant_id, 7})

      assert StreamBudget.get_effective_timeout(tenant_id, 30_000) == 10_000
    end

    test "budget_ratio <=20% caps at 5s" do
      tenant_id = unique_tenant_id()
      initial = StreamBudget.initial_budget()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      # Budget reduced to 20% of initial, but low utilization
      reduced_budget = div(initial, 5)
      :ets.insert(@stream_config_table, {tenant_id, reduced_budget})
      :ets.insert(@stream_counts_table, {tenant_id, 1})

      assert StreamBudget.get_effective_timeout(tenant_id, 30_000) == 5_000
    end

    test "budget_ratio <=50% caps at 10s" do
      tenant_id = unique_tenant_id()
      initial = StreamBudget.initial_budget()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      # Budget reduced to 40% of initial (between 20% and 50%), low utilization
      reduced_budget = div(initial * 4, 10)
      :ets.insert(@stream_config_table, {tenant_id, reduced_budget})
      :ets.insert(@stream_counts_table, {tenant_id, 1})

      assert StreamBudget.get_effective_timeout(tenant_id, 30_000) == 10_000
    end

    test "never increases timeout above base" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      # Even with a small base_timeout, pressure should never increase it
      :ets.insert(@stream_config_table, {tenant_id, 10})
      :ets.insert(@stream_counts_table, {tenant_id, 9})

      # Base is 3s, cap is 5s — should return min(3000, 5000) = 3000
      assert StreamBudget.get_effective_timeout(tenant_id, 3_000) == 3_000
    end
  end

  describe "tick handler (additive increase)" do
    test "idle tenant with reduced budget resets to initial on tick" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      config = StreamBudget.get_config()

      # Set a reduced budget with 0 active streams
      :ets.insert(@stream_config_table, {tenant_id, div(config.initial, 2)})
      # Ensure count is 0 (idle)
      :ets.insert(@stream_counts_table, {tenant_id, 0})

      # Trigger tick
      send(StreamBudget, :tick)

      assert_eventually(
        fn ->
          # Idle tenant with reduced budget should be cleaned up (entries deleted)
          # and budget broadcast with initial value
          case :ets.lookup(@stream_config_table, tenant_id) do
            [] ->
              # Entry was cleaned up — correct behavior
              :ok

            [{^tenant_id, budget}] ->
              # If a new claim re-initialized, it should be at initial
              assert budget == config.initial
          end
        end,
        timeout: 200
      )
    end

    test "additive increase when utilization below threshold and budget below initial" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      config = StreamBudget.get_config()
      reduced = div(config.initial, 2)

      # Set reduced budget with some active streams (low utilization)
      :ets.insert(@stream_config_table, {tenant_id, reduced})
      :ets.insert(@stream_counts_table, {tenant_id, 1})

      # Trigger tick
      send(StreamBudget, :tick)

      assert_eventually(
        fn ->
          {_active, budget} = StreamBudget.get_budget(tenant_id)
          # The server's own periodic tick can race the manual one, so the
          # budget may have grown by more than one step — assert additive
          # increase happened and stayed capped, not an exact single step.
          assert budget >= reduced + config.increase_step
          assert budget <= config.initial
        end,
        timeout: 200
      )
    end

    test "probes upward even at full utilization when no recent decrease" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      config = StreamBudget.get_config()
      reduced = div(config.initial, 2)

      # Reduced budget with active == budget (utilization 1.0). Sustained
      # demand pins utilization at 100%, so growth must NOT be gated on low
      # utilization — otherwise the budget can never recover mid-burst
      # (2026-07-08: pinned at 4096 for an entire Overload run).
      :ets.insert(@stream_config_table, {tenant_id, reduced})
      :ets.insert(@stream_counts_table, {tenant_id, reduced})

      send(StreamBudget, :tick)

      assert_eventually(
        fn ->
          {_active, budget} = StreamBudget.get_budget(tenant_id)
          assert budget >= reduced + config.increase_step
          assert budget <= config.initial
        end,
        timeout: 200
      )
    end

    test "holds (no probe) during the post-decrease cooldown" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      config = StreamBudget.get_config()

      # Seed a budget at initial with active streams, then report pressure:
      # the -20% decrease also stamps last_pressure, which must suppress the
      # upward probe for the cooldown window (2 tick periods).
      :ets.insert(@stream_config_table, {tenant_id, config.initial})
      :ets.insert(@stream_counts_table, {tenant_id, config.initial})
      StreamBudget.report_outbound_pressure(tenant_id)

      decreased = config.initial - div(config.initial, 5)

      assert_eventually(
        fn ->
          {_active, budget} = StreamBudget.get_budget(tenant_id)
          assert budget == decreased
        end,
        timeout: 200
      )

      # A tick right after the decrease must not grow the budget back.
      send(StreamBudget, :tick)
      Process.sleep(50)
      {_active, budget} = StreamBudget.get_budget(tenant_id)
      assert budget == decreased
    end

    test "grace ends at the episode hard deadline even while demand stays above budget" do
      tenant_id = unique_tenant_id()

      on_exit(fn ->
        cleanup_tenant(tenant_id)
        :ets.delete(@stream_grace_table, tenant_id)
      end)

      now = System.monotonic_time(:millisecond)

      # Grace with a live rolling expiry but an already-passed HARD deadline,
      # and demand pinned above the budget. Pre-fix, the tick re-extended the
      # rolling expiry indefinitely whenever active > budget, so a tenant that
      # never drained kept its pre-decrease admission forever and AIMD
      # shedding never bit (2026-07-08 review finding).
      :ets.insert(@stream_config_table, {tenant_id, 100})
      :ets.insert(@stream_counts_table, {tenant_id, 500})
      :ets.insert(@stream_grace_table, {tenant_id, 1000, now + 10_000, now - 1})

      send(StreamBudget, :tick)

      assert_eventually(
        fn ->
          # Deadline passed → tick must drop the window, not extend it.
          # (Enforcement then falls to the real budget — which the probe
          # recovery may already be growing, so no claim assertion here;
          # refusal-without-grace is covered by the claim_stream tests.)
          assert :ets.lookup(@stream_grace_table, tenant_id) == []
        end,
        timeout: 200
      )
    end

    test "claims within the pre-decrease budget are granted during the grace window" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      config = StreamBudget.get_config()

      # Tenant at full budget with matching demand, then a pressure decrease.
      :ets.insert(@stream_config_table, {tenant_id, config.initial})
      :ets.insert(@stream_counts_table, {tenant_id, config.initial})
      StreamBudget.report_outbound_pressure(tenant_id)

      decreased = config.initial - div(config.initial, 5)

      assert_eventually(
        fn ->
          {_active, budget} = StreamBudget.get_budget(tenant_id)
          assert budget == decreased
        end,
        timeout: 200
      )

      # A claim above the NEW budget but within the OLD one must still be
      # granted — the client is acting on the limit it was last told
      # (RFC 7540 §6.5.2). Without the grace window every decrease refuses
      # streams that were legal when the client sent them.
      :ets.insert(@stream_counts_table, {tenant_id, decreased})
      assert :ok == StreamBudget.claim_stream(tenant_id)

      # Beyond the pre-decrease budget the grace does not apply.
      :ets.insert(@stream_counts_table, {tenant_id, config.initial})
      assert {:error, :budget_exhausted} == StreamBudget.claim_stream(tenant_id)
    end

    test "budget capped at initial (additive increase never exceeds)" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      config = StreamBudget.get_config()
      # Set budget just below initial
      near_initial = config.initial - 10
      :ets.insert(@stream_config_table, {tenant_id, near_initial})
      :ets.insert(@stream_counts_table, {tenant_id, 1})

      send(StreamBudget, :tick)

      assert_eventually(
        fn ->
          {_active, budget} = StreamBudget.get_budget(tenant_id)
          assert budget == config.initial
        end,
        timeout: 200
      )
    end

    test "idle tenant with full budget is cleaned up" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      config = StreamBudget.get_config()

      # Full budget, 0 active
      :ets.insert(@stream_config_table, {tenant_id, config.initial})
      :ets.insert(@stream_counts_table, {tenant_id, 0})

      send(StreamBudget, :tick)

      assert_eventually(
        fn ->
          # Should be cleaned up
          assert :ets.lookup(@stream_config_table, tenant_id) == []
          assert :ets.lookup(@stream_counts_table, tenant_id) == []
        end,
        timeout: 200
      )
    end
  end

  describe "promise-sum admission" do
    test "claims beyond budget are admitted while within the advertised sum" do
      tenant_id = unique_tenant_id()
      on_exit(fn -> cleanup_tenant(tenant_id) end)

      config = StreamBudget.get_config()

      # This test process poses as a codec that advertised a huge
      # max_concurrent_streams: the tenant's promise sum now exceeds the
      # budget, so a compliant client's claims above the budget must be
      # admitted — refusing what we advertised is the bug this guards.
      {:ok, _} =
        Registry.register(ReactiveProxy.Http2HandlerRegistry, tenant_id, config.initial + 100)

      on_exit(fn -> Registry.unregister(ReactiveProxy.Http2HandlerRegistry, tenant_id) end)

      :ets.insert(@stream_config_table, {tenant_id, config.initial})
      :ets.insert(@stream_counts_table, {tenant_id, config.initial})

      # count is AT the budget → next claim exceeds it, but stays within the
      # advertised sum (initial + 100).
      assert :ok = StreamBudget.claim_stream(tenant_id)
    end

    test "claims beyond both budget and advertised sum are refused" do
      tenant_id = unique_tenant_id()
      on_exit(fn -> cleanup_tenant(tenant_id) end)

      config = StreamBudget.get_config()

      # Advertised sum BELOW the budget: the budget is the binding cap and
      # exceeding it (with no grace window) must refuse.
      {:ok, _} = Registry.register(ReactiveProxy.Http2HandlerRegistry, tenant_id, 10)
      on_exit(fn -> Registry.unregister(ReactiveProxy.Http2HandlerRegistry, tenant_id) end)

      :ets.insert(@stream_config_table, {tenant_id, config.initial})
      :ets.insert(@stream_counts_table, {tenant_id, config.initial})

      assert {:error, :budget_exhausted} = StreamBudget.claim_stream(tenant_id)
    end
  end

  describe "recovery gating (last unsustainable budget)" do
    # Surgical state edit on the shared singleton: touch only this test's
    # tenant key so concurrent tests' cooldown stamps stay intact. Clearing
    # the tenant from last_decrease/last_pressure skips the 2-tick cooldown
    # without sleeping through it.
    defp seed_recovery_memory(tenant_id, level) do
      :sys.replace_state(StreamBudget, fn state ->
        levels = Map.get(state, :last_unsustainable_budget, %{})

        state
        |> Map.put(:last_unsustainable_budget, Map.put(levels, tenant_id, level))
        |> Map.update!(:last_decrease, &Map.delete(&1, tenant_id))
        |> Map.update!(:last_pressure, &Map.delete(&1, tenant_id))
      end)
    end

    test "decrease remembers the budget level at which it fired" do
      tenant_id = unique_tenant_id()
      on_exit(fn -> cleanup_tenant(tenant_id) end)

      config = StreamBudget.get_config()
      :ets.insert(@stream_config_table, {tenant_id, config.initial})
      :ets.insert(@stream_counts_table, {tenant_id, config.initial})

      StreamBudget.report_outbound_pressure(tenant_id)

      assert_eventually(
        fn ->
          levels = :sys.get_state(StreamBudget) |> Map.get(:last_unsustainable_budget, %{})
          assert Map.get(levels, tenant_id) == config.initial
        end,
        timeout: 200
      )
    end

    test "recovery is linear (+increase_step) at or above 75% of the last unsustainable level" do
      tenant_id = unique_tenant_id()
      on_exit(fn -> cleanup_tenant(tenant_id) end)

      config = StreamBudget.get_config()
      # Recovery memory 10_000 → target 7_500 (75% wall), ceiling 8_500. Start
      # at 7_800, above the target, so correct recovery is linear (+increase_step
      # per tick). A buggy deficit-proportional step would be
      # div(10_000 - 7_800, 10) = 220 — deliberately NOT a multiple of
      # increase_step (50). So a fast step makes the accumulated delta
      # non-divisible by increase_step, while any number of linear steps keeps
      # it an exact multiple. That makes the check below immune to the shared
      # server's periodic tick racing (or bursting several) against the manual
      # one — no fragile "at most N ticks" magnitude bound needed.
      start = config.initial - div(config.initial, 4) + 6 * config.increase_step
      seed_recovery_memory(tenant_id, config.initial)
      :ets.insert(@stream_config_table, {tenant_id, start})
      :ets.insert(@stream_counts_table, {tenant_id, 1})

      send(StreamBudget, :tick)

      assert_eventually(
        fn ->
          {_active, budget} = StreamBudget.get_budget(tenant_id)
          assert budget > start
        end,
        timeout: 200
      )

      {_active, budget} = StreamBudget.get_budget(tenant_id)
      delta = budget - start
      # Recovery happened, and every step was linear: a deficit-proportional
      # step (220) would leave a non-zero remainder, N linear steps never do.
      assert delta > 0
      assert rem(delta, config.increase_step) == 0
    end

    test "recovery is deficit-proportional below 75% of the last unsustainable level" do
      tenant_id = unique_tenant_id()
      on_exit(fn -> cleanup_tenant(tenant_id) end)

      config = StreamBudget.get_config()
      # Level 10_000 → recovery target 7_500. Start at 5_000 (below target):
      # first tick must add (7_500-5_000)/10 = 250 > increase_step — the
      # recently-sustainable region is re-entered fast, not nudged.
      start = div(config.initial, 2)
      target = config.initial - div(config.initial, 4)
      fast_step = div(target - start, 10)
      assert fast_step > config.increase_step

      seed_recovery_memory(tenant_id, config.initial)
      :ets.insert(@stream_config_table, {tenant_id, start})
      :ets.insert(@stream_counts_table, {tenant_id, 1})

      send(StreamBudget, :tick)

      assert_eventually(
        fn ->
          {_active, budget} = StreamBudget.get_budget(tenant_id)
          assert budget >= start + fast_step
          assert budget < config.initial
        end,
        timeout: 200
      )
    end

    test "idle cleanup clears the tenant's recovery memory" do
      tenant_id = unique_tenant_id()
      on_exit(fn -> cleanup_tenant(tenant_id) end)

      config = StreamBudget.get_config()
      seed_recovery_memory(tenant_id, config.initial)
      # Idle (0 active) with reduced budget → the tick's cleanup branch fires.
      :ets.insert(@stream_config_table, {tenant_id, div(config.initial, 2)})
      :ets.insert(@stream_counts_table, {tenant_id, 0})

      send(StreamBudget, :tick)

      assert_eventually(
        fn ->
          levels = :sys.get_state(StreamBudget) |> Map.get(:last_unsustainable_budget, %{})
          refute Map.has_key?(levels, tenant_id)
        end,
        timeout: 200
      )
    end
  end

  describe "tick handler (fair-share growth broadcast)" do
    test "broadcasts the fair share to registered connections when the count changes" do
      tenant_id = unique_tenant_id()
      on_exit(fn -> cleanup_tenant(tenant_id) end)

      config = StreamBudget.get_config()

      # Stand in for a codec connection: join the per-tenant broadcast registry.
      {:ok, _} = Registry.register(ReactiveProxy.Http2HandlerRegistry, tenant_id, nil)

      # Healthy budget at initial, one active stream (low utilization) — the
      # branch that grows connections toward their fair share.
      :ets.insert(@stream_config_table, {tenant_id, config.initial})
      :ets.insert(@stream_counts_table, {tenant_id, 1})

      # The stability gate never broadcasts against a count seen for the first
      # time, so it takes (at least) two ticks: one to record, one to fire.
      # The server's own periodic tick races the manual ones (it may have
      # already recorded the count), so don't assert WHICH tick fires — only
      # that the broadcast arrives with the right fair share: 70% of budget ÷ 1
      # connection (30% headroom absorbs the deferred-release phantom-claim
      # race — calibrated 2026-07-10, see broadcast_budget_update; the codec
      # clamps to its ceiling when it applies this).
      send(StreamBudget, :tick)
      send(StreamBudget, :tick)
      assert_receive {:stream_budget_update, per_connection}, 1_000
      assert per_connection == div(config.initial * 7, 10)

      # Count unchanged and already broadcast → no re-broadcast until the
      # periodic rebroadcast window (5 ticks) elapses — no SETTINGS churn.
      send(StreamBudget, :tick)
      refute_receive {:stream_budget_update, _}, 300
    end
  end

  describe "stats/0" do
    test "returns stats for active tenants" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      StreamBudget.claim_stream(tenant_id)

      stats = StreamBudget.stats()
      tenant_stats = Enum.find(stats, &(&1.tenant_id == tenant_id))

      assert tenant_stats != nil
      assert tenant_stats.active == 1
      assert tenant_stats.budget == StreamBudget.initial_budget()
    end
  end

  describe "claimant janitor" do
    # Claim `n` slots from a separate process and leave it parked without
    # releasing — the leak scenario (ConnectionTracker's stale sweep kills a
    # non-trapping handler mid-request, so its `after` release never runs).
    defp claim_from_process(tenant_id, n) do
      parent = self()

      pid =
        spawn(fn ->
          for _ <- 1..n, do: :ok = StreamBudget.claim_stream(tenant_id)
          send(parent, {:claimed, self()})

          receive do
            :never -> :ok
          end
        end)

      assert_receive {:claimed, ^pid}, 1_000
      pid
    end

    test "reclaims claims when the claiming process is killed without releasing" do
      tenant_id = unique_tenant_id()
      on_exit(fn -> cleanup_tenant(tenant_id) end)

      pid = claim_from_process(tenant_id, 3)
      {active, _} = StreamBudget.get_budget(tenant_id)
      assert active == 3

      # Brutal kill — exit signal, no `after`/cleanup runs in the claimant.
      Process.exit(pid, :kill)

      assert_eventually(
        fn ->
          {active, _} = StreamBudget.get_budget(tenant_id)
          assert active == 0
        end,
        timeout: 1_000
      )
    end

    test "does not reclaim claims the process already released" do
      tenant_id = unique_tenant_id()
      on_exit(fn -> cleanup_tenant(tenant_id) end)

      parent = self()

      pid =
        spawn(fn ->
          :ok = StreamBudget.claim_stream(tenant_id)
          :ok = StreamBudget.claim_stream(tenant_id)
          :ok = StreamBudget.release_stream(tenant_id)
          send(parent, {:done, self()})

          receive do
            :never -> :ok
          end
        end)

      assert_receive {:done, ^pid}, 1_000
      Process.exit(pid, :kill)

      # Only the single unreleased claim is reclaimed; the count must settle
      # at 0, not go "negative" (the floor) from double-releasing.
      assert_eventually(
        fn ->
          {active, _} = StreamBudget.get_budget(tenant_id)
          assert active == 0
        end,
        timeout: 1_000
      )
    end

    test "reclaim only releases the dead process's claims" do
      tenant_id = unique_tenant_id()
      on_exit(fn -> cleanup_tenant(tenant_id) end)

      victim = claim_from_process(tenant_id, 2)
      survivor = claim_from_process(tenant_id, 1)

      Process.exit(victim, :kill)

      assert_eventually(
        fn ->
          {active, _} = StreamBudget.get_budget(tenant_id)
          assert active == 1
        end,
        timeout: 1_000
      )

      # Cleanup: the survivor's claim goes back via its own death.
      Process.exit(survivor, :kill)

      assert_eventually(
        fn ->
          {active, _} = StreamBudget.get_budget(tenant_id)
          assert active == 0
        end,
        timeout: 1_000
      )
    end

    test "increments the since-boot total_reclaimed counter" do
      tenant_id = unique_tenant_id()
      on_exit(fn -> cleanup_tenant(tenant_id) end)

      before_total = StreamBudget.total_reclaimed()
      pid = claim_from_process(tenant_id, 2)
      Process.exit(pid, :kill)

      assert_eventually(
        fn ->
          assert StreamBudget.total_reclaimed() >= before_total + 2
        end,
        timeout: 1_000
      )
    end

    test "emits reclaim telemetry" do
      tenant_id = unique_tenant_id()
      on_exit(fn -> cleanup_tenant(tenant_id) end)

      handler_id = "stream-budget-reclaim-#{tenant_id}"
      parent = self()

      :telemetry.attach(
        handler_id,
        [:reactive_proxy, :stream_budget, :reclaimed],
        fn _event, measurements, metadata, _ ->
          send(parent, {:reclaimed, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      pid = claim_from_process(tenant_id, 2)
      Process.exit(pid, :kill)

      assert_receive {:reclaimed, %{count: 2}, %{tenant_id: ^tenant_id}}, 1_000
    end
  end

  describe "crash recovery" do
    test "release without prior claim floors at 0" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      # Simulate crash recovery: release streams that were never claimed in this ETS
      :ok = StreamBudget.release_stream(tenant_id)
      :ok = StreamBudget.release_stream(tenant_id)

      {active, _} = StreamBudget.get_budget(tenant_id)
      assert active == 0
    end

    test "claim works after ETS entry manually deleted (simulates crash)" do
      tenant_id = unique_tenant_id()

      on_exit(fn -> cleanup_tenant(tenant_id) end)

      # Claim some streams
      StreamBudget.claim_stream(tenant_id)
      StreamBudget.claim_stream(tenant_id)

      # Simulate crash: delete ETS entries
      :ets.delete(@stream_counts_table, tenant_id)
      :ets.delete(@stream_config_table, tenant_id)

      # Should work again from fresh state
      assert :ok = StreamBudget.claim_stream(tenant_id)

      {active, budget} = StreamBudget.get_budget(tenant_id)
      assert active == 1
      assert budget == StreamBudget.initial_budget()
    end
  end

  describe "config" do
    test "initial_budget/0 returns configured value" do
      initial = StreamBudget.initial_budget()
      assert is_integer(initial)
      assert initial > 0
    end

    test "min_per_connection/0 returns configured value" do
      min_per_conn = StreamBudget.min_per_connection()
      assert is_integer(min_per_conn)
      assert min_per_conn > 0
    end

    test "get_config/0 returns full config map" do
      config = StreamBudget.get_config()

      assert is_map(config)
      assert Map.has_key?(config, :initial)
      assert Map.has_key?(config, :min)
      assert Map.has_key?(config, :min_per_connection)
      assert Map.has_key?(config, :increase_step)
      assert Map.has_key?(config, :tick_ms)

      assert config.initial > 0
      assert config.min > 0
      assert config.min <= config.initial
      assert config.increase_step > 0
      assert config.tick_ms > 0
    end
  end
end
