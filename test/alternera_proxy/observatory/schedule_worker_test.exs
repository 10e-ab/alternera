defmodule AlterneraProxy.Observatory.ScheduleWorkerTest do
  @moduledoc """
  Tests for `Observatory.ScheduleWorker` (027): due-matching with an injected
  clock, invalid-cron resilience, disabled-schedule/feature-flag skips, and
  the dedup contract of the enqueued execute job.

  Oban runs `:inline` in test config, so every assertion about enqueued jobs
  is wrapped in `Oban.Testing.with_testing_mode(:manual, ...)` — otherwise the
  execute job (and then PullWorker, with its git calls) would run inline.
  """
  # async, in the `:observatory` group. The Observatory env keys it changes
  # are process-scoped (`ScopedEnv.put_test_override/2`), and so is the
  # feature flag (`Licensing.put_test_override/2`). The group keeps it apart
  # from the other modules that run PullWorker or watch `observatory:runs`;
  # `Logger.put_module_level/2` on PullWorker is global, but nothing outside
  # the group runs PullWorker.
  use AlterneraProxy.DataCase, async: true, group: :observatory
  use Oban.Testing, repo: AlterneraProxy.ObanRepo

  @moduletag :use_oban_repo

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Observatory.Schedule
  alias AlterneraProxy.Observatory.ScheduleWorker
  alias AlterneraProxy.Observatory.Target
  alias AlterneraProxy.ScopedEnv

  @actor AlterneraProxy.SystemActor.new()

  # A minute where "*/2" matches (even minute)
  @even_minute ~U[2026-07-25 12:04:00Z]
  # A minute where "*/2" does not match
  @odd_minute ~U[2026-07-25 12:05:00Z]

  setup do
    features = Application.get_env(:alternera_proxy, :features, %{})
    Licensing.put_test_override(:features, Map.put(features, :observatory_enabled, true))

    target =
      Target
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "sw-target-#{System.unique_integer([:positive])}",
          proxy_host: "127.0.0.1",
          phoenix_host: "127.0.0.1"
        },
        actor: @actor
      )
      |> Ash.create!()

    {:ok, target: target}
  end

  defp create_schedule(target, attrs) do
    base = %{
      name: "sw-#{System.unique_integer([:positive])}",
      cron_schedule: "*/2 * * * *",
      test_type: :system,
      target_id: target.id
    }

    Schedule
    |> Ash.Changeset.for_create(:create, Map.merge(base, attrs), actor: @actor)
    |> Ash.create!()
  end

  describe "download schedules (037)" do
    test "a download schedule enqueues its protocol, not just its type", %{target: target} do
      schedule =
        create_schedule(target, %{test_type: :download, options: %{"protocol" => "http2"}})

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert :ok =
                 perform_job(ScheduleWorker, %{
                   "action" => "execute",
                   "schedule_id" => schedule.id
                 })

        # `protocol` singular is a different key from load's `protocols`
        # plural; dropping it would run the wrong leg every night.
        assert_enqueued(
          worker: AlterneraProxy.Observatory.PullWorker,
          args: %{"test_type" => "download", "protocol" => "http2", "trigger" => "scheduled"}
        )
      end)
    end
  end

  describe "pipeline load schedules (047)" do
    test "a preset and pipeline axes travel to the run; the trigger UI's `mode` does not",
         %{target: target} do
      schedule =
        create_schedule(target, %{
          test_type: :load,
          options: %{
            "preset" => "pipeline-smoke",
            "doors" => ["reverse"],
            "pipeline_profiles" => ["transform:full"],
            "modes" => ["compiled"],
            "replicates" => 3,
            "ceilings" => %{"max_held_bytes_settled" => 0},
            "mode" => "ui-only"
          }
        })

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert :ok =
                 perform_job(ScheduleWorker, %{
                   "action" => "execute",
                   "schedule_id" => schedule.id
                 })

        assert [job] = all_enqueued(worker: AlterneraProxy.Observatory.PullWorker)

        assert %{
                 "test_type" => "load",
                 "preset" => "pipeline-smoke",
                 "doors" => ["reverse"],
                 "pipeline_profiles" => ["transform:full"],
                 "modes" => ["compiled"],
                 "replicates" => 3,
                 "ceilings" => %{"max_held_bytes_settled" => 0}
               } = job.args

        refute Map.has_key?(job.args, "mode")
      end)
    end
  end

  describe "due?/2" do
    test "matches when the cron fires at the given minute" do
      assert ScheduleWorker.due?("*/2 * * * *", @even_minute)
      refute ScheduleWorker.due?("*/2 * * * *", @odd_minute)
    end

    test "invalid cron logs and returns false (never raises)" do
      refute ScheduleWorker.due?("garbage", @even_minute)
    end
  end

  describe "schedule_due_schedules/1" do
    test "enqueues an execute job for a due schedule", %{target: target} do
      schedule = create_schedule(target, %{})

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert :ok = ScheduleWorker.schedule_due_schedules(@even_minute)

        assert_enqueued(
          worker: ScheduleWorker,
          args: %{"action" => "execute", "schedule_id" => schedule.id}
        )
      end)
    end

    test "does not enqueue when the cron does not match", %{target: target} do
      create_schedule(target, %{})

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert :ok = ScheduleWorker.schedule_due_schedules(@odd_minute)
        refute_enqueued(worker: ScheduleWorker)
      end)
    end

    test "skips disabled schedules", %{target: target} do
      create_schedule(target, %{enabled: false})

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert :ok = ScheduleWorker.schedule_due_schedules(@even_minute)
        refute_enqueued(worker: ScheduleWorker)
      end)
    end

    test "a schedule with an invalid stored cron is skipped without crashing", %{target: target} do
      # Bypass save-time validation by writing the row directly (simulates
      # legacy/corrupted data)
      schedule = create_schedule(target, %{})

      import Ecto.Query

      {1, _} =
        AlterneraProxy.Repo.update_all(
          from(s in "observatory_schedules", where: s.id == type(^schedule.id, :binary_id)),
          set: [cron_schedule: "not a cron"]
        )

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert :ok = ScheduleWorker.schedule_due_schedules(@even_minute)
        refute_enqueued(worker: ScheduleWorker)
      end)
    end
  end

  describe "execute action" do
    test "enqueues PullWorker with schedule/target/type args", %{target: target} do
      schedule = create_schedule(target, %{test_type: :load, options: %{"payloads" => ["small"]}})

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert :ok =
                 perform_job(ScheduleWorker, %{
                   "action" => "execute",
                   "schedule_id" => schedule.id
                 })

        assert_enqueued(
          worker: AlterneraProxy.Observatory.PullWorker,
          args: %{
            "test_type" => "load",
            "schedule_id" => schedule.id,
            "target_id" => target.id
          }
        )
      end)
    end

    test "last run is recorded ONCE, by PullWorker when the run exists", %{target: target} do
      # Review finding on PR #70: an early last_run_at write in ScheduleWorker
      # left a window where last_run_at was ahead of last_run_id. PullWorker's
      # record_schedule_run/2 is now the single writer of both.
      schedule = create_schedule(target, %{})

      # Compiled-mode skip path keeps PullWorker deterministic (no git)
      tmp = Path.join(System.tmp_dir!(), "sw-noop-#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp)
      on_exit(fn -> File.rm_rf!(tmp) end)

      ScopedEnv.put_test_override(:observatory_source_root, tmp)

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert :ok =
                 perform_job(ScheduleWorker, %{
                   "action" => "execute",
                   "schedule_id" => schedule.id
                 })

        # ScheduleWorker itself records nothing
        {:ok, after_enqueue} = Ash.get(Schedule, schedule.id, actor: @actor)
        assert after_enqueue.last_run_at == nil
        assert after_enqueue.last_run_id == nil

        assert [pull_job] = all_enqueued(worker: AlterneraProxy.Observatory.PullWorker)
        assert :ok = perform_job(AlterneraProxy.Observatory.PullWorker, pull_job.args)
      end)

      {:ok, reloaded} = Ash.get(Schedule, schedule.id, actor: @actor)
      assert %DateTime{} = reloaded.last_run_at
      assert is_binary(reloaded.last_run_id)

      {:ok, run} =
        Ash.get(AlterneraProxy.Observatory.TestRun, reloaded.last_run_id, actor: @actor)

      assert run.schedule_id == schedule.id
    end

    test "a deleted schedule is a benign skip" do
      Oban.Testing.with_testing_mode(:manual, fn ->
        assert :ok =
                 perform_job(ScheduleWorker, %{
                   "action" => "execute",
                   "schedule_id" => Ash.UUID.generate()
                 })
      end)
    end

    test "a disabled schedule is not executed", %{target: target} do
      schedule = create_schedule(target, %{enabled: false})

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert :ok =
                 perform_job(ScheduleWorker, %{
                   "action" => "execute",
                   "schedule_id" => schedule.id
                 })

        refute_enqueued(worker: AlterneraProxy.Observatory.PullWorker)
      end)
    end
  end

  describe "feature gating" do
    test "tick is a no-op when observatory is disabled", %{target: target} do
      features = Application.get_env(:alternera_proxy, :features, %{})

      Licensing.put_test_override(:features, Map.put(features, :observatory_enabled, false))

      create_schedule(target, %{})

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert :ok = perform_job(ScheduleWorker, %{})
        refute_enqueued(worker: ScheduleWorker)
      end)
    end
  end
end
