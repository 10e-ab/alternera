defmodule Alternera.Pipelines.TriggersRunnerTest do
  @moduledoc """
  Pipeline triggers (`Pipelines.Trigger`, `Pipelines.Triggers`) apart from
  a run's own call: what a save refuses, the cron times, the lease, the
  state writes, the share of a spread trigger, and a runner.

  A runner the test starts takes on its `$callers` (`Runner.start_link/1`),
  and its tasks with it, so its runs and writes go through the test's own
  sandbox connection and read the knobs the test sets with
  `Alternera.ScopedEnv.put_test_override/2`. A run's call and its recording
  are `TriggersTest`'s.
  """
  use ExUnit.Case, async: true

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.TestHelpers
  import ExUnit.CaptureLog

  alias Alternera.LogLevelHelpers
  alias Alternera.Pipelines.Trigger
  alias Alternera.Pipelines.Triggers.Coordinator
  alias Alternera.Pipelines.Triggers.Lease
  alias Alternera.Pipelines.Triggers.Runner
  alias Alternera.Pipelines.Triggers.State
  alias Alternera.Pipelines.Triggers.Timing
  alias Alternera.Pipelines.Triggers.Unit
  alias Alternera.Pipelines.TriggerState
  alias Alternera.Repo
  alias Alternera.ScopedEnv

  @moduletag timeout: 60_000

  setup do
    checkout_proxy_repos!(shared: false)
    tenant = create_tenant()
    user = create_client(tenant, %{pipelines_may_act_as: true})
    %{tenant: tenant, user: user}
  end

  defp return_step(template),
    do: %{"id" => "return", "plugin" => "return", "settings" => %{"value" => template}}

  defp callee(ctx, implementation, attrs \\ %{}) do
    insert_pipeline(
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          name: "consumer #{System.unique_integer([:positive])}",
          host_pattern: "queue.invalid",
          enabled: true,
          private: true,
          before: [],
          implementation: implementation,
          after: []
        },
        attrs
      )
    )
  end

  defp trigger(ctx, pipeline, attrs \\ %{}) do
    Trigger
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          name: "s#{System.unique_integer([:positive])}",
          pipeline_id: pipeline.id,
          as_client_id: ctx.user.id,
          mode: :interval,
          interval_ms: 60_000
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create(authorize?: false)
  end

  defp trigger!(ctx, pipeline, attrs \\ %{}) do
    {:ok, trigger} = trigger(ctx, pipeline, attrs)
    trigger
  end

  defp error_text({:error, %{errors: errors}}),
    do: Enum.map_join(errors, "; ", &Exception.message/1)

  describe "a save refuses" do
    test "a missing required input", ctx do
      pipeline =
        callee(ctx, [return_step("x")], %{parameters: [%{"name" => "who", "required" => true}]})

      assert error_text(trigger(ctx, pipeline)) =~ "required inputs have no value: who"
    end

    test "a constant input that is not text, of the wrong type, or one its schema refuses, never showing it",
         ctx do
      pipeline =
        callee(ctx, [return_step("x")], %{
          parameters: [
            %{"name" => "count", "type" => "number"},
            %{
              "name" => "order",
              "type" => "json",
              "schema" => %{"type" => "object", "required" => ["id"]}
            }
          ]
        })

      assert error_text(trigger(ctx, pipeline, %{inputs: %{"count" => "three"}})) =~
               "the input count is not a number"

      message = error_text(trigger(ctx, pipeline, %{inputs: %{"order" => ~s({"ref":"s3cr3t"})}}))
      assert message =~ "the input order does not match its schema: $: missing id"
      refute message =~ "s3cr3t"

      # A run stores each input as text, which an object is not.
      assert error_text(trigger(ctx, pipeline, %{inputs: %{"order" => %{"id" => 1}}})) =~
               "the input order must be text, true, false or a number"

      assert {:ok, _} = trigger(ctx, pipeline, %{inputs: %{"order" => ~s({"id":1})}})
      assert {:ok, _} = trigger(ctx, pipeline, %{inputs: %{"count" => 3}})
      assert {:ok, _} = trigger(ctx, pipeline, %{inputs: %{"order" => "{{ORDER}}"}})

      # A name with stray spaces fills the parameter at a run, so it is
      # checked as that parameter.
      assert error_text(trigger(ctx, pipeline, %{inputs: %{" order " => "{}"}})) =~
               "the input order does not match its schema: $: missing id"

      assert error_text(
               trigger(ctx, pipeline, %{inputs: %{"order" => ~s({"id":1}), "order " => "{}"}})
             ) =~ "two inputs are both named order once trimmed"
    end

    test "spread on a cron or interval trigger", ctx do
      result = trigger(ctx, callee(ctx, [return_step("x")]), %{placement: :spread})
      assert error_text(result) =~ "only a continuous or source trigger can spread"
    end

    test "a cron expression that does not parse, and a zone that does not exist", ctx do
      pipeline = callee(ctx, [return_step("x")])

      assert error_text(trigger(ctx, pipeline, %{mode: :cron, cron: "every day"})) =~
               "does not parse"

      assert error_text(
               trigger(ctx, pipeline, %{mode: :cron, cron: "0 3 * * *", timezone: "Mars/Base"})
             ) =~
               "is not a time zone"
    end

    test "a client not granted to pipelines", ctx do
      other = create_client(ctx.tenant, %{pipelines_may_act_as: false})
      result = trigger(ctx, callee(ctx, [return_step("x")]), %{as_client_id: other.id})
      assert error_text(result) =~ "granted to pipelines"
    end

    test "enabling past the tenant's cap", ctx do
      pipeline = callee(ctx, [return_step("x")])
      trigger!(ctx, pipeline, %{enabled: true, mode: :continuous, max_parallel: 15})

      result = trigger(ctx, pipeline, %{enabled: true, mode: :continuous, max_parallel: 6})
      assert error_text(result) =~ "would run 21 at once; max_trigger_runs is 20"

      # Disabled, it does not count.
      assert {:ok, _} = trigger(ctx, pipeline, %{mode: :continuous, max_parallel: 6})
    end
  end

  describe "cron times" do
    defp next(cron, zone, iso) do
      {:ok, expression} = Timing.parse(cron)
      {:ok, at, 0} = DateTime.from_iso8601(iso)
      {:ok, next} = Timing.next_cron(expression, zone, at)
      DateTime.to_iso8601(next)
    end

    test "five fields fire on the minute, six on the second" do
      assert next("*/15 * * * *", "Etc/UTC", "2026-11-13T10:07:30Z") == "2026-11-13T10:15:00Z"
      assert next("*/10 * * * * *", "Etc/UTC", "2026-11-13T10:07:31Z") == "2026-11-13T10:07:40Z"
    end

    test "are strictly later than the time given" do
      assert next("0 * * * *", "Etc/UTC", "2026-11-13T10:00:00Z") == "2026-11-13T11:00:00Z"
    end

    test "are read in the trigger's zone" do
      assert next("0 3 * * *", "Europe/Stockholm", "2026-11-13T00:00:00Z") ==
               "2026-11-13T02:00:00Z"
    end

    test "skip a local time the clocks jump over" do
      # 02:30 does not exist in Stockholm on 2026-03-29.
      assert next("30 2 * * *", "Europe/Stockholm", "2026-03-28T12:00:00Z") ==
               "2026-03-30T00:30:00Z"
    end

    test "the next few, in UTC, or why there are none" do
      {:ok, at, 0} = DateTime.from_iso8601("2026-11-13T00:00:00Z")

      assert {:ok, times} = Timing.next_crons("0 3 * * *", "Europe/Stockholm", 2, at)

      assert Enum.map(times, &DateTime.to_iso8601/1) ==
               ["2026-11-13T02:00:00Z", "2026-11-14T02:00:00Z"]

      assert {:error, _message} = Timing.next_crons("not a cron", "Etc/UTC", 2, at)
      assert {:error, _message} = Timing.next_crons("0 3 * * *", "Nowhere/Else", 2, at)
    end

    test "run a repeated local time once" do
      # 02:30 occurs twice in Stockholm on 2026-10-25: first at 00:30 UTC.
      assert next("30 2 * * *", "Europe/Stockholm", "2026-10-24T12:00:00Z") ==
               "2026-10-25T00:30:00Z"

      assert next("30 2 * * *", "Europe/Stockholm", "2026-10-25T00:30:00Z") ==
               "2026-10-26T01:30:00Z"
    end
  end

  describe "the lease" do
    test "is free, then renewed, held against another node, and taken when it expired", ctx do
      trigger = trigger!(ctx, callee(ctx, [return_step("x")]))

      assert {:ok, :free} = Lease.acquire({trigger.id, nil}, ctx.tenant.id, :a@host)
      assert {:ok, :renewed} = Lease.acquire({trigger.id, nil}, ctx.tenant.id, :a@host)
      assert :held = Lease.acquire({trigger.id, nil}, ctx.tenant.id, :b@host)

      Repo.query!(
        "UPDATE pipeline_trigger_states SET lease_expires_at = now() - interval '1 second' " <>
          "WHERE trigger_id = $1",
        [Ecto.UUID.dump!(trigger.id)]
      )

      assert {:ok, :expired} = Lease.acquire({trigger.id, nil}, ctx.tenant.id, :b@host)
    end

    test "tells apart instances that share a node name, as unclustered ones do", ctx do
      trigger = trigger!(ctx, callee(ctx, [return_step("x")]))

      assert {:ok, :free} = Lease.acquire({trigger.id, nil}, ctx.tenant.id, "nonode@nohost#one")
      assert :held = Lease.acquire({trigger.id, nil}, ctx.tenant.id, "nonode@nohost#two")
      assert Lease.node_name("nonode@nohost#one") == "nonode@nohost"
      assert Lease.holder() =~ ~r/^#{Regex.escape(to_string(node()))}#.+/
      assert Lease.holder() == Lease.holder()
    end

    test "released at shutdown is free for the next node", ctx do
      trigger = trigger!(ctx, callee(ctx, [return_step("x")]))

      assert {:ok, :free} = Lease.acquire({trigger.id, nil}, ctx.tenant.id, :a@host)
      :ok = Lease.release({trigger.id, nil}, :a@host)
      assert {:ok, :free} = Lease.acquire({trigger.id, nil}, ctx.tenant.id, :b@host)
    end
  end

  describe "the state" do
    test "adds the counters and keeps the newest runs first", ctx do
      trigger = trigger!(ctx, callee(ctx, [return_step("x")]))
      at = DateTime.utc_now()

      first =
        State.empty()
        |> State.add_started()
        |> State.add_run(%{outcome: :done, at: at, duration_ms: 5, error: nil, exchange_id: nil})

      second =
        State.empty()
        |> State.add_skipped()
        |> State.add_run(%{
          outcome: :failed,
          at: at,
          duration_ms: 7,
          error: "boom",
          exchange_id: nil
        })

      :ok = State.flush({trigger.id, nil}, ctx.tenant.id, first, 0, 0)
      :ok = State.flush({trigger.id, nil}, ctx.tenant.id, second, 1, 0)

      state =
        Ash.get!(
          TriggerState,
          %{
            trigger_id: trigger.id,
            environment_id: Unit.live_uuid()
          },
          authorize?: false
        )

      assert %{started: 1, done: 1, failed: 1, skipped: 1, failures_in_row: 1} = state

      assert [%{"outcome" => "failed", "error" => "boom"}, %{"outcome" => "done"}] =
               state.last_runs
    end
  end

  describe "the share of a spread trigger" do
    test "splits the loops over the members, the remainder from the ring's owner on" do
      trigger = %Trigger{
        id: Ecto.UUID.generate(),
        tenant_id: Ecto.UUID.generate(),
        mode: :continuous,
        placement: :spread,
        max_parallel: 5
      }

      members = [:a@host, :b@host, :c@host]
      shares = Enum.map(members, &Coordinator.share(trigger, members, &1))

      assert Enum.sum(shares) == 5
      assert Enum.sort(shares) == [1, 2, 2]
      assert Coordinator.share(trigger, members, :d@host) == 0
    end
  end

  describe "a runner" do
    # A runner writes what its runs did every 2 000 ms: more often here, so
    # a test waits on the runs it needs (`counted/3`), not on a write.
    setup do
      ScopedEnv.put_test_override(:trigger_state_flush_every_ms, 100)
      :ok
    end

    test "keeps a continuous consumer running and writes what it did", ctx do
      # No floor under the empty runs (the next test is the floor's): two
      # of them come `idle_delay_ms` apart, not a second.
      ScopedEnv.put_test_override(:trigger_empty_run_floor_ms, 0)

      trigger =
        trigger!(ctx, callee(ctx, [return_step("")]), %{
          mode: :continuous,
          idle_delay_ms: 100,
          record_runs: false
        })

      {:ok, pid} = Runner.start_link({trigger, 1})
      wait_until(fn -> counted(trigger, pid, :empty) >= 2 end, 2_000)
      Runner.stop(pid)

      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 10_000

      state =
        Ash.get!(
          TriggerState,
          %{
            trigger_id: trigger.id,
            environment_id: Unit.live_uuid()
          },
          authorize?: false
        )

      assert state.empty >= 2
      assert state.failed == 0
      assert state.lease_node == nil
    end

    # A consumer whose poll returns at once (an SQS receive whose wait the
    # trigger's short timeout rounded to 0) ran back to back: over a
    # hundred empty runs a second, each one recorded.
    test "starts an empty continuous run at most once a second per loop", ctx do
      trigger =
        trigger!(ctx, callee(ctx, [return_step("")]), %{
          mode: :continuous,
          idle_delay_ms: 0,
          record_runs: false
        })

      started_at = System.monotonic_time(:millisecond)
      {:ok, pid} = Runner.start_link({trigger, 1})
      wait_until(fn -> counted(trigger, pid, :empty) >= 2 end, 2_000)
      elapsed = System.monotonic_time(:millisecond) - started_at
      Runner.stop(pid)

      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 10_000

      # The second run started a second after the first did, at the
      # earliest; back to back, both would have ended within milliseconds.
      assert elapsed >= 990

      state =
        Ash.get!(
          TriggerState,
          %{
            trigger_id: trigger.id,
            environment_id: Unit.live_uuid()
          },
          authorize?: false
        )

      assert state.empty in 2..3
    end

    # The monotonic clock can be negative: a backoff measured against zero
    # once blocked a trigger for good after its first failure.
    test "keeps an interval trigger running after a failed run, once its backoff ends", ctx do
      failing = %{
        "id" => "boom",
        "plugin" => "respond",
        "settings" => %{"status" => 500, "body" => "queue said no"}
      }

      trigger =
        trigger!(ctx, callee(ctx, [failing]), %{
          interval_ms: 1_000,
          backoff_base_ms: 100,
          backoff_max_ms: 200,
          record_runs: false
        })

      # A save takes no interval under a second; the runner runs the trigger
      # it is given, and at 100 ms the ticks fall inside the backoff, so a
      # run also waits a block out.
      trigger = %{trigger | interval_ms: 100}

      {:ok, pid} = Runner.start_link({trigger, 1})
      wait_until(fn -> counted(trigger, pid, :failed) >= 3 end, 2_000)
      Runner.stop(pid)

      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 10_000

      state =
        Ash.get!(
          TriggerState,
          %{
            trigger_id: trigger.id,
            environment_id: Unit.live_uuid()
          },
          authorize?: false
        )

      assert state.failed >= 3
      assert state.failures_in_row == state.failed
      # The trigger records no runs, so the answer's text is not kept either.
      assert [%{"outcome" => "failed", "error" => "500"} | _] = state.last_runs

      # A new runner counts on from the stored failures.
      {:ok, again} = Runner.start_link({trigger, 1})
      wait_until(fn -> counted(trigger, again, :failed) > state.failed end, 2_000)
      Runner.stop(again)
      ref = Process.monitor(again)
      assert_receive {:DOWN, ^ref, :process, ^again, :normal}, 10_000

      after_restart =
        Ash.get!(
          TriggerState,
          %{
            trigger_id: trigger.id,
            environment_id: Unit.live_uuid()
          },
          authorize?: false
        )

      assert after_restart.failures_in_row == after_restart.failed
      assert after_restart.failed > state.failed
    end

    # An interval trigger runs when its runner starts holding: an update
    # that re-armed it ran it again at every save.
    test "keeps an interval trigger's next run across an update that leaves its timing", ctx do
      trigger =
        trigger!(ctx, callee(ctx, [return_step("")]), %{interval_ms: 60_000, record_runs: false})

      {:ok, pid} = Runner.start_link({trigger, 1})
      wait_until(fn -> counted(trigger, pid, :started) == 1 end)

      %{tick: tick} = :sys.get_state(pid)

      for n <- 1..3 do
        Runner.update(pid, %{trigger | name: "renamed-#{n}"}, 1)
      end

      # The updates are handled (`:sys.get_state/1` comes after the casts),
      # and the tick armed by the first run still stands, its minute ahead:
      # an update that re-armed the trigger replaces it with one due at
      # once. No run started meanwhile.
      state = :sys.get_state(pid)
      assert state.tick == tick
      assert Process.read_timer(tick) > 50_000
      assert counted(trigger, pid, :started) == 1

      ref = Process.monitor(pid)
      Runner.stop(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 10_000

      assert Ash.get!(
               TriggerState,
               %{
                 trigger_id: trigger.id,
                 environment_id: Unit.live_uuid()
               },
               authorize?: false
             ).started == 1

      refute Runner.stopping?(trigger.id)
    end

    # A planned handover by the coordinator (a ring change): the stopping
    # runner keeps its lease while its last run ends, so the next node finds
    # it held, then free, and never waits out `timeout_ms` as it does after
    # a lost node's lease expired. The lease's 15 s are skipped by expiring
    # it in the row; a renewal is sent by hand.
    test "keeps its lease while a stopping run ends, then frees it", ctx do
      {pid, ref, open, trigger} = holding_with_open_run(ctx)
      Runner.stop(pid)

      expire_lease(trigger.id)
      send(pid, :renew)
      _sync = :sys.get_state(pid)

      assert :held = Lease.acquire({trigger.id, nil}, ctx.tenant.id, :next@host)

      end_run(pid, open)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 10_000

      assert {:ok, :free} = Lease.acquire({trigger.id, nil}, ctx.tenant.id, :next@host)
    end

    # A node that shuts down (a rolling restart) ends its runs in the
    # runner's `terminate/2`, which keeps the lease the same way.
    test "keeps its lease while its node shuts down, then frees it", ctx do
      {pid, ref, open, trigger} = holding_with_open_run(ctx)
      Process.unlink(pid)
      stopper = Task.async(fn -> GenServer.stop(pid, :shutdown, 30_000) end)

      # `terminate/2` is waiting on the open run once the stop is under way.
      wait_until(fn ->
        {:current_stacktrace, frames} = Process.info(pid, :current_stacktrace)
        Enum.any?(frames, &match?({Runner, :terminate, _arity, _location}, &1))
      end)

      expire_lease(trigger.id)
      send(pid, :renew)
      wait_until(fn -> lease_valid?(trigger.id) end)

      assert :held = Lease.acquire({trigger.id, nil}, ctx.tenant.id, :next@host)

      end_run(pid, open)
      assert_receive {:DOWN, ^ref, :process, ^pid, :shutdown}, 10_000
      Task.await(stopper)

      assert {:ok, :free} = Lease.acquire({trigger.id, nil}, ctx.tenant.id, :next@host)
    end

    # Another node took the lease (this runner was cut off): the stopping
    # runner gives it up, says so, and does not take it back.
    test "gives up its lease while stopping once another node holds it", ctx do
      # The test log level is `:none`: let the runner's warnings through.
      LogLevelHelpers.raise_module_level(Runner, :warning)

      {pid, ref, open, trigger} = holding_with_open_run(ctx)
      Runner.stop(pid)

      expire_lease(trigger.id)
      assert {:ok, :expired} = Lease.acquire({trigger.id, nil}, ctx.tenant.id, :next@host)

      log =
        capture_log([level: :warning], fn ->
          send(pid, :renew)
          assert %{renew: nil, holding?: false} = :sys.get_state(pid)
        end)

      assert log =~ "could not keep its lease (:held)"
      assert {:ok, :renewed} = Lease.acquire({trigger.id, nil}, ctx.tenant.id, :next@host)

      end_run(pid, open)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 10_000
      assert {:ok, :renewed} = Lease.acquire({trigger.id, nil}, ctx.tenant.id, :next@host)
    end

    # A lease released or reset under a stopping runner is not taken back,
    # so the next node may take it at once.
    test "does not take back a lease released while stopping", ctx do
      {pid, ref, open, trigger} = holding_with_open_run(ctx)
      Runner.stop(pid)

      Repo.query!(
        "UPDATE pipeline_trigger_states SET lease_node = NULL, lease_expires_at = NULL " <>
          "WHERE trigger_id = $1",
        [Ecto.UUID.dump!(trigger.id)]
      )

      capture_log(fn ->
        send(pid, :renew)
        assert %{holding?: false} = :sys.get_state(pid)
      end)

      assert {:ok, :free} = Lease.acquire({trigger.id, nil}, ctx.tenant.id, :next@host)

      end_run(pid, open)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 10_000
    end
  end

  # A runner of a new interval trigger, holding its lease, its first run
  # ended, and a run held open by a ref the test answers (`end_run/2`).
  defp holding_with_open_run(ctx) do
    trigger =
      trigger!(ctx, callee(ctx, [return_step("")]), %{interval_ms: 60_000, record_runs: false})

    {:ok, pid} = Runner.start_link({trigger, 1})
    ref = Process.monitor(pid)

    wait_until(fn ->
      state = :sys.get_state(pid)
      state.holding? and state.in_flight == %{}
    end)

    open = make_ref()
    :sys.replace_state(pid, &%{&1 | in_flight: Map.put(&1.in_flight, open, DateTime.utc_now())})
    {pid, ref, open, trigger}
  end

  defp lease_valid?(trigger_id) do
    %{rows: [[valid?]]} =
      Repo.query!(
        "SELECT lease_expires_at > now() FROM pipeline_trigger_states WHERE trigger_id = $1",
        [Ecto.UUID.dump!(trigger_id)]
      )

    valid?
  end

  defp end_run(pid, open) do
    result = %{
      outcome: :empty,
      at: DateTime.utc_now(),
      duration_ms: 0,
      error: nil,
      exchange_id: nil
    }

    send(pid, {open, result})
  end

  defp expire_lease(trigger_id),
    do:
      Repo.query!(
        "UPDATE pipeline_trigger_states SET lease_expires_at = now() - interval '1 second' " <>
          "WHERE trigger_id = $1",
        [Ecto.UUID.dump!(trigger_id)]
      )

  # What the runner's runs did, written and held for its next write. The
  # runner writes its pending counts itself (`flush/1`, between messages),
  # so it is suspended while both are read: a write between the two reads
  # moved a run from pending to written unseen, and an exact count read 0.
  defp counted(trigger, pid, key) do
    :sys.suspend(pid)

    try do
      written =
        case Ash.get(
               TriggerState,
               %{trigger_id: trigger.id, environment_id: Unit.live_uuid()},
               authorize?: false
             ) do
          {:ok, state} -> Map.fetch!(state, key)
          {:error, _not_written_yet} -> 0
        end

      written + Map.fetch!(:sys.get_state(pid).pending, key)
    after
      :sys.resume(pid)
    end
  end

  defp wait_until(check, attempts \\ 800) do
    cond do
      check.() -> :ok
      attempts == 0 -> flunk("the runner never got there")
      true -> Process.sleep(5) && wait_until(check, attempts - 1)
    end
  end
end
