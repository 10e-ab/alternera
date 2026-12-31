defmodule Alternera.Observatory.TestRunOrphanCleanupTest do
  @moduledoc """
  Verifies prompt, instance-scoped cleanup of observatory runs left `:running`
  or `:pending` by a restart:

    * `TestRun.fail_own_orphaned_runs/1` fails THIS instance's own pre-boot
      running runs, and its pending runs no job will execute; it spares
      another instance's runs, post-boot runs, and pending runs whose job is
      still to come (a run waiting for its own restart).
    * `OrphanSweepWorker` fails running runs owned by a DEAD instance, sparing
      live instances' runs.
  """
  use Alternera.DataCase, async: true

  # The boot cleanup reads `oban_jobs` to see which pending runs still have a job.
  @moduletag :use_oban_repo

  import Ecto.Query

  alias Alternera.InstanceIdentity
  alias Alternera.ObanRepo
  alias Alternera.Observatory.RestartWorker
  alias Alternera.Observatory.TestRun
  alias Alternera.Observatory.TestWorker
  alias Alternera.Repo
  alias Alternera.Workers.OrphanSweepWorker

  defp insert_run(attrs) do
    id = Uniq.UUID.uuid7()
    now = DateTime.utc_now()

    record =
      Map.merge(
        %{
          id: Ecto.UUID.dump!(id),
          type: "system",
          status: "running",
          trigger: "scheduled",
          inserted_at: now,
          updated_at: now
        },
        attrs
      )

    {1, _} = Repo.insert_all("observatory_test_runs", [record])
    id
  end

  defp status_of(id) do
    Repo.one(
      from(r in "observatory_test_runs", where: r.id == type(^id, :binary_id), select: r.status)
    )
  end

  defp put_heartbeat(instance_id, last_heartbeat_at) do
    now = DateTime.utc_now()

    {1, _} =
      Repo.insert_all("instance_registry", [
        %{
          id: Ecto.UUID.dump!(Uniq.UUID.uuid7()),
          instance_id: instance_id,
          node_name: "test",
          started_at: last_heartbeat_at,
          last_heartbeat_at: last_heartbeat_at,
          inserted_at: now,
          updated_at: now
        }
      ])

    :ok
  end

  defp insert_pending_run do
    insert_run(%{
      status: "pending",
      instance_id: InstanceIdentity.id(),
      started_at: nil,
      inserted_at: minutes_ago(2)
    })
  end

  defp insert_job(changeset, attrs \\ %{}) do
    changeset |> Ecto.Changeset.change(attrs) |> ObanRepo.insert!()
  end

  defp summary_of(id) do
    Repo.one(
      from(r in "observatory_test_runs",
        where: r.id == type(^id, :binary_id),
        select: r.failure_summary
      )
    )
  end

  defp minutes_ago(n), do: DateTime.add(DateTime.utc_now(), -n, :minute)

  describe "fail_own_orphaned_runs/1 (boot cleanup)" do
    test "fails own pre-boot running runs; spares others and post-boot" do
      me = InstanceIdentity.id()
      boot_time = DateTime.utc_now()

      own = insert_run(%{status: "running", instance_id: me, started_at: minutes_ago(5)})

      other =
        insert_run(%{status: "running", instance_id: "other-inst", started_at: minutes_ago(5)})

      post_boot =
        insert_run(%{
          status: "running",
          instance_id: me,
          started_at: DateTime.add(boot_time, 60, :second)
        })

      pending = insert_run(%{status: "pending", instance_id: me, started_at: nil})

      TestRun.fail_own_orphaned_runs(boot_time)

      assert status_of(own) == "failed", "own pre-boot running run must be failed"
      assert status_of(other) == "running", "another instance's run must be spared"
      assert status_of(post_boot) == "running", "a run started after boot must be spared"
      assert status_of(pending) == "pending", "a run created after boot must be spared"
    end
  end

  describe "fail_own_orphaned_runs/1 and pending runs" do
    test "spares a run waiting for its own restart" do
      run = insert_pending_run()
      args = %{"run_id" => run, "test_type" => "system"}

      # As RestartWorker leaves things when it halts: the test job is
      # scheduled, its own job is stuck in `executing`.
      args
      |> RestartWorker.new()
      |> insert_job(%{state: "executing", attempted_at: minutes_ago(1)})

      args |> RestartWorker.test_worker_job() |> insert_job()

      TestRun.fail_own_orphaned_runs(DateTime.utc_now())

      assert status_of(run) == "pending"
    end

    test "spares a run whose job this VM has already picked up" do
      run = insert_pending_run()
      boot_time = minutes_ago(1)

      %{"run_id" => run, "test_type" => "system"}
      |> TestWorker.new()
      |> insert_job(%{state: "executing", attempted_at: DateTime.utc_now()})

      TestRun.fail_own_orphaned_runs(boot_time)

      assert status_of(run) == "pending"
    end

    test "fails a run whose job died with the previous VM, and one with no job" do
      interrupted = insert_pending_run()
      jobless = insert_pending_run()
      finished = insert_pending_run()

      %{"run_id" => interrupted, "test_type" => "load"}
      |> TestWorker.new()
      |> insert_job(%{state: "executing", attempted_at: minutes_ago(1)})

      %{"run_id" => finished, "test_type" => "load"}
      |> TestWorker.new()
      |> insert_job(%{state: "completed"})

      TestRun.fail_own_orphaned_runs(DateTime.utc_now())

      for run <- [interrupted, jobless, finished] do
        assert status_of(run) == "failed"
        assert summary_of(run) == "Interrupted by server restart"
      end
    end

    # Without its sandbox checkout, every query on ObanRepo raises.
    @tag use_oban_repo: false
    test "an unreadable job table leaves pending runs alone and still fails running ones" do
      pending = insert_pending_run()

      running =
        insert_run(%{
          status: "running",
          instance_id: InstanceIdentity.id(),
          started_at: minutes_ago(5)
        })

      TestRun.fail_own_orphaned_runs(DateTime.utc_now())

      assert status_of(pending) == "pending"
      assert status_of(running) == "failed"
    end

    test "a running run is failed even with a job still queued for it" do
      run =
        insert_run(%{
          status: "running",
          instance_id: InstanceIdentity.id(),
          started_at: minutes_ago(5)
        })

      %{"run_id" => run, "test_type" => "system"} |> TestWorker.new() |> insert_job()

      TestRun.fail_own_orphaned_runs(DateTime.utc_now())

      assert status_of(run) == "failed"
    end
  end

  describe "OrphanSweepWorker (dead-instance runs)" do
    test "fails running runs owned by a dead instance, spares live instances' runs" do
      dead = "dead-run-inst-#{System.unique_integer([:positive])}"
      live = "live-run-inst-#{System.unique_integer([:positive])}"

      put_heartbeat(dead, minutes_ago(5))
      put_heartbeat(live, DateTime.utc_now())

      dead_run = insert_run(%{status: "running", instance_id: dead})
      live_run = insert_run(%{status: "running", instance_id: live})
      dead_pending = insert_run(%{status: "pending", instance_id: dead})

      assert :ok = OrphanSweepWorker.perform(%Oban.Job{})

      assert status_of(dead_run) == "failed", "dead instance's running run must be failed"
      assert status_of(live_run) == "running", "live instance's run must be spared"
      assert status_of(dead_pending) == "pending", "pending runs are not failed by the sweeper"
    end
  end
end
