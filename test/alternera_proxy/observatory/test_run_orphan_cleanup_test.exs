defmodule AlterneraProxy.Observatory.TestRunOrphanCleanupTest do
  @moduledoc """
  Verifies prompt, instance-scoped cleanup of observatory runs left `:running`
  by a restart:

    * `TestRun.fail_own_orphaned_runs/1` fails THIS instance's own pre-boot
      running runs, and spares another instance's runs, post-boot runs, and
      pending runs.
    * `OrphanSweepWorker` fails running runs owned by a DEAD instance, sparing
      live instances' runs.
  """
  use AlterneraProxy.DataCase, async: true

  import Ecto.Query

  alias AlterneraProxy.InstanceIdentity
  alias AlterneraProxy.Observatory.TestRun
  alias AlterneraProxy.Repo
  alias AlterneraProxy.Workers.OrphanSweepWorker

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

  defp minutes_ago(n), do: DateTime.add(DateTime.utc_now(), -n, :minute)

  describe "fail_own_orphaned_runs/1 (boot cleanup)" do
    test "fails own pre-boot running runs; spares others, post-boot, and pending" do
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
      assert status_of(pending) == "pending", "pending runs are left to the timeout worker"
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
