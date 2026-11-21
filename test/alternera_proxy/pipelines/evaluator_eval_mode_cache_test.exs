defmodule AlterneraProxy.Pipelines.EvaluatorEvalModeCacheTest do
  @moduledoc """
  Stale-while-revalidate behaviour of the evaluation-mode cache.

  The point of the rework: after the first request for a tenant, the
  compilation-status read never lands on a request again. An expired entry is
  served as-is and rebuilt in a background task. The expiry still bounds how
  long a second instance can miss a peer's activation (invalidation is a
  node-local `:ets.delete`), it just isn't a request-path cost any more.

  `async: false` — the cache is one process-wide named ETS table, and the
  background refresh runs in a `Task` that needs the shared sandbox owner
  `checkout_proxy_repos!/0` installs.
  """
  use ExUnit.Case, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines
  @table :pipelines_cache

  # Entry ages, expressed against the module's own thresholds so the test
  # tracks them rather than hard-coding numbers that can drift apart.
  @ttl_ms 300_000
  @max_stale_ms 900_000
  @lock_ms 30_000

  # A mode no real fetch can produce, so "was the stale value served?" and
  # "was it refetched?" are distinguishable without stubbing anything.
  @sentinel {:compiled, __MODULE__.NeverCompiled, 4242}

  setup do
    checkout_proxy_repos!()
    tenant = create_tenant()

    on_exit(fn ->
      :ets.delete(@table, {tenant.id, :eval_mode})
      :ets.delete(@table, {tenant.id, :eval_mode_refreshing})
      :ets.delete(@table, {tenant.id, :eval_mode_retry_after})
    end)

    {:ok,
     tenant: tenant,
     key: {tenant.id, :eval_mode},
     lock: {tenant.id, :eval_mode_refreshing},
     retry: {tenant.id, :eval_mode_retry_after}}
  end

  # A refresh claim (`SingleFlight`) taken `age_ms` ago, with no owner.
  defp claim_row(lock, age_ms),
    do: {lock, nil, System.monotonic_time(:millisecond) - age_ms, make_ref()}

  # Plant an entry aged `age_ms` in the past.
  defp plant(key, mode, age_ms) do
    :ets.insert(@table, {key, {mode, System.monotonic_time(:millisecond) - age_ms}})
  end

  defp cached(key) do
    case :ets.lookup(@table, key) do
      [{^key, {mode, _at}}] -> mode
      [] -> :absent
    end
  end

  defp attach_refresh_telemetry do
    parent = self()
    handler = "eval-mode-refresh-#{inspect(parent)}"

    :telemetry.attach_many(
      handler,
      [
        [:alternera_proxy, :pipelines, :eval_mode, :refresh_scheduled],
        [:alternera_proxy, :pipelines, :eval_mode, :refreshed],
        [:alternera_proxy, :pipelines, :eval_mode, :refresh_failed]
      ],
      fn event, measurements, metadata, _ ->
        send(parent, {:telemetry, List.last(event), measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    :ok
  end

  describe "fresh entry" do
    test "is served without a DB read or a refresh", ctx do
      attach_refresh_telemetry()
      plant(ctx.key, @sentinel, div(@ttl_ms, 2))

      assert Pipelines.Evaluator.get_evaluation_mode(ctx.tenant.id) == @sentinel
      refute_receive {:telemetry, :refresh_scheduled, _, _}, 100

      # Untouched — not even the timestamp was bumped.
      assert cached(ctx.key) == @sentinel
    end
  end

  describe "expired but within the staleness ceiling" do
    test "serves the stale mode and refreshes in the background", ctx do
      attach_refresh_telemetry()
      plant(ctx.key, @sentinel, @ttl_ms + 1_000)

      # The caller gets the stale answer immediately — it does NOT block on
      # the read that is about to happen.
      assert Pipelines.Evaluator.get_evaluation_mode(ctx.tenant.id) == @sentinel

      assert_receive {:telemetry, :refresh_scheduled, %{age: age}, %{tenant_id: tid}}, 500
      assert tid == ctx.tenant.id
      assert age >= @ttl_ms

      # …and the background task then replaces it with the real mode. The
      # tenant has never compiled, so that is :interpreted.
      assert_receive {:telemetry, :refreshed, %{committed: 1}, %{mode: :interpreted}}, 2_000
      assert cached(ctx.key) == :interpreted
      assert Pipelines.Evaluator.get_evaluation_mode(ctx.tenant.id) == :interpreted
    end

    test "only one of many concurrent callers starts a refresh", ctx do
      attach_refresh_telemetry()

      # Hold the slot so the refresh cannot complete and re-arm the entry
      # between our calls; the entry therefore stays stale for all 20.
      :ets.insert(@table, claim_row(ctx.lock, 0))
      plant(ctx.key, @sentinel, @ttl_ms + 1_000)

      for _ <- 1..20 do
        assert Pipelines.Evaluator.get_evaluation_mode(ctx.tenant.id) == @sentinel
      end

      refute_receive {:telemetry, :refresh_scheduled, _, _}, 100
    end

    test "a slot whose holder died is stolen rather than wedging the tenant", ctx do
      attach_refresh_telemetry()

      # A lock left behind by a task that was killed before its `after`.
      :ets.insert(@table, claim_row(ctx.lock, @lock_ms + 1_000))
      plant(ctx.key, @sentinel, @ttl_ms + 1_000)

      assert Pipelines.Evaluator.get_evaluation_mode(ctx.tenant.id) == @sentinel
      assert_receive {:telemetry, :refresh_scheduled, _, _}, 500
      assert_receive {:telemetry, :refreshed, %{committed: 1}, _}, 2_000
    end

    test "a refresh in flight when the cache is re-primed does not resurrect its value", ctx do
      # The ordering hazard: a refresh reads version N, an activation to N+1
      # lands and primes the cache, then the refresh writes N back and pins it
      # for a full TTL. `commit_refresh/5` must drop the write instead.
      #
      # Made deterministic with the sandbox: the shared owner has ONE
      # connection, and while this process holds it inside a transaction the
      # refresh task's compilation-status read queues behind it. So the
      # re-prime below is guaranteed to land while the task is "in the DB".
      attach_refresh_telemetry()
      plant(ctx.key, @sentinel, @ttl_ms + 1_000)
      newer = {:compiled, __MODULE__.JustActivated, 7}

      AlterneraProxy.Repo.transaction(fn ->
        assert Pipelines.Evaluator.get_evaluation_mode(ctx.tenant.id) == @sentinel
        assert_receive {:telemetry, :refresh_scheduled, _, _}, 500

        # What the activation leaves behind while the refresh is blocked.
        :ets.insert(@table, {ctx.key, {newer, System.monotonic_time(:millisecond)}})
      end)

      # The task now completes its read and must find its expected entry gone.
      assert_receive {:telemetry, :refreshed, %{committed: 0}, _}, 5_000
      assert cached(ctx.key) == newer
    end

    test "a mode change drops the per-host pipeline gate derived from the old mode", ctx do
      # host_has_pipelines verdicts are computed from the mode and have no TTL; a
      # refresh that changes the mode must invalidate them or apply_pipelines keeps
      # skipping hosts the new version has rules for.
      attach_refresh_telemetry()
      host_key = {ctx.tenant.id, :host_has_pipelines, "api.example.com"}
      :ets.insert(@table, {host_key, false})
      on_exit(fn -> :ets.delete(@table, host_key) end)

      # Entry says compiled (the sentinel); the DB says interpreted — a change.
      plant(ctx.key, @sentinel, @ttl_ms + 1_000)
      assert Pipelines.Evaluator.get_evaluation_mode(ctx.tenant.id) == @sentinel
      assert_receive {:telemetry, :refreshed, %{committed: 1}, %{mode: :interpreted}}, 2_000

      assert :ets.lookup(@table, host_key) == []
    end

    test "an unchanged mode leaves the per-host pipeline gate alone", ctx do
      attach_refresh_telemetry()
      host_key = {ctx.tenant.id, :host_has_pipelines, "api.example.com"}
      :ets.insert(@table, {host_key, false})
      on_exit(fn -> :ets.delete(@table, host_key) end)

      plant(ctx.key, :interpreted, @ttl_ms + 1_000)
      assert Pipelines.Evaluator.get_evaluation_mode(ctx.tenant.id) == :interpreted
      assert_receive {:telemetry, :refreshed, %{committed: 1}, %{mode: :interpreted}}, 2_000

      assert :ets.lookup(@table, host_key) == [{host_key, false}]
    end
  end

  describe "past the staleness ceiling" do
    test "the caller pays for a synchronous read", ctx do
      attach_refresh_telemetry()
      plant(ctx.key, @sentinel, @max_stale_ms + 1_000)

      # No stale serve: an entry this old means refresh has not been landing,
      # so we answer from the DB rather than vouch for it.
      assert Pipelines.Evaluator.get_evaluation_mode(ctx.tenant.id) == :interpreted
      assert cached(ctx.key) == :interpreted
      refute_receive {:telemetry, :refresh_scheduled, _, _}, 100
    end
  end

  describe "cold cache" do
    test "reads through and caches", ctx do
      assert cached(ctx.key) == :absent
      assert Pipelines.Evaluator.get_evaluation_mode(ctx.tenant.id) == :interpreted
      assert cached(ctx.key) == :interpreted
    end
  end

  describe "invalidation" do
    test "drops the entry and any in-flight refresh's slot", ctx do
      plant(ctx.key, @sentinel, 0)
      :ets.insert(@table, claim_row(ctx.lock, 0))

      Pipelines.Evaluator.invalidate_eval_mode_cache(ctx.tenant.id)

      assert cached(ctx.key) == :absent
      assert :ets.lookup(@table, ctx.lock) == []
    end

    test "refresh_eval_mode_cache/1 leaves a fresh entry behind", ctx do
      plant(ctx.key, @sentinel, @ttl_ms + 1_000)

      assert :ok = Pipelines.Evaluator.refresh_eval_mode_cache(ctx.tenant.id)
      assert cached(ctx.key) == :interpreted

      # Fresh, so the very next read is a pure cache hit.
      attach_refresh_telemetry()
      assert Pipelines.Evaluator.get_evaluation_mode(ctx.tenant.id) == :interpreted
      refute_receive {:telemetry, :refresh_scheduled, _, _}, 100
    end
  end

  describe "unreadable compilation status" do
    # A tenant id that is not a uuid makes the Ash read fail rather than
    # return an empty list — the shape a DB blip produces.
    @bogus "not-a-uuid"

    setup do
      key = {@bogus, :eval_mode}
      retry = {@bogus, :eval_mode_retry_after}
      lock = {@bogus, :eval_mode_refreshing}

      on_exit(fn ->
        :ets.delete(@table, key)
        :ets.delete(@table, retry)
        :ets.delete(@table, lock)
      end)

      {:ok, key: key, retry: retry, lock: lock}
    end

    test "is not cached as :interpreted", ctx do
      # The old code collapsed a failed read into :interpreted and cached it,
      # dropping the tenant off its compiled rules for a full TTL.
      assert Pipelines.Evaluator.get_evaluation_mode(@bogus) == :interpreted
      assert cached(ctx.key) == :absent
    end

    test "opens a retry window so a failing DB is not hit on every request", ctx do
      assert Pipelines.Evaluator.get_evaluation_mode(@bogus) == :interpreted
      assert [{_, retry_after}] = :ets.lookup(@table, ctx.retry)
      assert retry_after > System.monotonic_time(:millisecond)

      # Inside the window the answer comes back without a read. Observable:
      # the retry_after stamp is not pushed forward by a second failure.
      assert Pipelines.Evaluator.get_evaluation_mode(@bogus) == :interpreted
      assert [{_, ^retry_after}] = :ets.lookup(@table, ctx.retry)
    end

    test "past the staleness ceiling, a failed read serves the stale mode rather than a guess",
         ctx do
      # The ceiling exists to re-confirm an idle tenant's mode. If the
      # confirmation FAILS, the confirmed-but-old mode is still the better
      # answer — this was the one tier where a compiled tenant used to drop
      # to interpreted during an outage.
      plant(ctx.key, @sentinel, @max_stale_ms + 1_000)

      assert Pipelines.Evaluator.get_evaluation_mode(@bogus) == @sentinel
      # …and the entry is left alone for the next attempt.
      assert cached(ctx.key) == @sentinel
      assert [{_, _}] = :ets.lookup(@table, ctx.retry)
    end

    test "a failed background refresh opens the retry window and keeps serving stale", ctx do
      attach_refresh_telemetry()
      plant(ctx.key, @sentinel, @ttl_ms + 1_000)

      assert Pipelines.Evaluator.get_evaluation_mode(@bogus) == @sentinel
      assert_receive {:telemetry, :refresh_scheduled, _, _}, 500
      assert_receive {:telemetry, :refresh_failed, _, %{reason: :fetch_failed}}, 2_000

      assert cached(ctx.key) == @sentinel
      assert [{_, _}] = :ets.lookup(@table, ctx.retry)

      # The next stale hit does NOT spawn another task — that is the fan-out
      # the window prevents.
      assert Pipelines.Evaluator.get_evaluation_mode(@bogus) == @sentinel
      refute_receive {:telemetry, :refresh_scheduled, _, _}, 100
    end

    test "invalidation clears the retry window", ctx do
      assert Pipelines.Evaluator.get_evaluation_mode(@bogus) == :interpreted
      assert [_] = :ets.lookup(@table, ctx.retry)

      Pipelines.Evaluator.invalidate_eval_mode_cache(@bogus)
      assert :ets.lookup(@table, ctx.retry) == []
    end
  end
end
