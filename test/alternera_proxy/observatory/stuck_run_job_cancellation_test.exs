defmodule AlterneraProxy.Observatory.StuckRunJobCancellationTest do
  @moduledoc """
  Run execution is pinned to the instance that started the run, so a job whose
  instance never comes back sits `available` on a queue nobody polls. If that
  instance ever did return it would execute a run already marked failed, so
  `StuckRunCleanupWorker` cancels a failed run's not-yet-executing jobs.

  The matching is by run id rather than by queue age precisely so that jobs
  legitimately waiting behind a long-running run (the observatory queues have
  concurrency 1, and a run may take an hour) are never cancelled.
  """
  # async, grouped: runs and `oban_jobs` rows sit in this test's private
  # sandbox, so no other test sees them. What stays shared is the global
  # `observatory:runs` topic, and the `:observatory` group keeps the modules
  # that broadcast on it or watch it from running at the same time. A
  # broadcast from outside the group (the async TestWorker tests) names a run
  # this sandbox cannot read, which the page answers with a reload of its own
  # list.
  use AlterneraProxy.DataCase, async: true, group: :observatory
  use Oban.Testing, repo: AlterneraProxy.ObanRepo

  @moduletag :use_oban_repo

  import Ecto.Query

  alias AlterneraProxy.ObanRepo
  alias AlterneraProxy.Observatory
  alias AlterneraProxy.Observatory.StuckRunCleanupWorker
  alias AlterneraProxy.Observatory.TestRun
  alias AlterneraProxy.Observatory.TestWorker
  alias AlterneraProxy.Repo

  @actor AlterneraProxy.SystemActor.new()

  # Older than the 5-minute pending timeout the cleanup worker uses.
  defp insert_stale_pending_run do
    id = Uniq.UUID.uuid7()
    long_ago = DateTime.add(DateTime.utc_now(), -30, :minute)

    {1, _} =
      Repo.insert_all("observatory_test_runs", [
        %{
          id: Ecto.UUID.dump!(id),
          type: "load",
          status: "pending",
          trigger: "manual",
          inserted_at: long_ago,
          updated_at: long_ago
        }
      ])

    id
  end

  defp job_state(job_id) do
    ObanRepo.one(from(j in Oban.Job, where: j.id == ^job_id, select: j.state))
  end

  test "cancels a failed run's queued job, and spares a healthy run's job" do
    stale_run_id = insert_stale_pending_run()

    # A second run that is NOT stuck — its queued job must survive, which is
    # what a queue-wide age sweep would get wrong.
    healthy_run =
      TestRun.create!(%{type: :load, trigger: :manual}, actor: @actor)

    {stale_job, healthy_job} =
      Oban.Testing.with_testing_mode(:manual, fn ->
        {:ok, stale_job} =
          %{"run_id" => stale_run_id, "test_type" => "load"}
          |> TestWorker.new(queue: Observatory.instance_queue())
          |> Oban.insert()

        {:ok, healthy_job} =
          %{"run_id" => healthy_run.id, "test_type" => "load"}
          |> TestWorker.new(queue: Observatory.instance_queue())
          |> Oban.insert()

        {stale_job, healthy_job}
      end)

    assert job_state(stale_job.id) == "available"

    # The cleanup itself must also run under the manual engine: Oban's default
    # test mode is :inline, whose engine no-ops cancel_job (it never persists
    # jobs), so the cancellation would appear to succeed and change nothing.
    assert :ok =
             Oban.Testing.with_testing_mode(:manual, fn ->
               StuckRunCleanupWorker.perform(%Oban.Job{args: %{}})
             end)

    assert Ash.get!(TestRun, stale_run_id, actor: @actor).status == :failed
    assert job_state(stale_job.id) == "cancelled"

    assert Ash.get!(TestRun, healthy_run.id, actor: @actor).status == :pending
    assert job_state(healthy_job.id) == "available"
  end
end
