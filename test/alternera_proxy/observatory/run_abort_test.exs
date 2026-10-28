defmodule AlterneraProxy.Observatory.RunAbortTest do
  @moduledoc """
  Aborting an Observatory run.

  A run is a row, an Oban job and an OS process tree at once, so these tests
  pin the two halves that make an abort STICK regardless of where the worker
  is: the row becomes `:cancelled` and cannot be relabelled afterwards, and
  the run's not-yet-executing jobs are cancelled so the rest of a batch does
  not start behind it.
  """
  # async, grouped: runs and `oban_jobs` rows sit in this test's private
  # sandbox, so no other test sees them. What stays shared is the global
  # `observatory:runs` topic, and the `:observatory` group keeps the modules
  # that broadcast on it or watch it from running at the same time. A
  # broadcast from outside the group (the async TestWorker tests) names a run
  # this sandbox cannot read, which the page answers with a reload of its own
  # list.
  use AlterneraProxy.DataCase, async: true, group: :observatory

  # Aborting cancels the run's Oban jobs, which reads and writes `oban_jobs`
  # through the Oban repo — sandboxed only under this tag.
  @moduletag :use_oban_repo
  use Oban.Testing, repo: AlterneraProxy.ObanRepo

  @moduletag :use_oban_repo

  import Ecto.Query

  alias AlterneraProxy.ObanRepo
  alias AlterneraProxy.Observatory.RunAbort
  alias AlterneraProxy.Observatory.TestRun
  alias AlterneraProxy.Observatory.TestWorker

  @actor AlterneraProxy.SystemActor.new()

  defp create_run(type, status) do
    run =
      TestRun.create!(
        %{type: type, protocol: "http1", trigger: :manual, git_sha: "abc", git_branch: "main"},
        actor: @actor
      )

    case status do
      :running -> TestRun.start!(run.id, %{}, actor: @actor)
      :pending -> run
    end
  end

  describe "abort/3" do
    test "a running run becomes cancelled, with the operator named" do
      run = create_run(:download, :running)

      assert {:ok, cancelled} =
               RunAbort.abort(run.id, @actor, reason: "Aborted by jo@example.com")

      assert cancelled.status == :cancelled
      assert cancelled.failure_summary == "Aborted by jo@example.com"
      assert cancelled.finished_at
    end

    test "a pending run — one that never started a process — is abortable too" do
      run = create_run(:load, :pending)

      assert {:ok, cancelled} = RunAbort.abort(run.id, @actor)
      assert cancelled.status == :cancelled
    end

    test "works for every run type" do
      for type <- [:system, :load, :conformance, :download] do
        run = create_run(type, :running)
        assert {:ok, %{status: :cancelled}} = RunAbort.abort(run.id, @actor), "failed for #{type}"
      end
    end

    test "a finished run is refused — abort is not a way to rewrite history" do
      run = create_run(:download, :running)

      TestRun.complete!(
        run.id,
        %{status: :passed, finished_at: DateTime.utc_now()},
        actor: @actor
      )

      assert {:error, :not_abortable} = RunAbort.abort(run.id, @actor)
      assert Ash.get!(TestRun, run.id, actor: @actor).status == :passed
    end

    test "an unknown run is an error, not a crash" do
      assert {:error, :not_found} = RunAbort.abort(Ash.UUID.generate(), @actor)
    end

    test "an aborted run is no longer active, so the trigger button re-enables" do
      run = create_run(:download, :running)
      assert TestRun.has_active_run?(:download)

      {:ok, _} = RunAbort.abort(run.id, @actor)

      refute TestRun.has_active_run?(:download)
    end
  end

  describe "the worker cannot un-cancel an aborted run" do
    test "a late completion keeps the cancelled status and reason" do
      # The worker that was executing the run unwinds a moment after the
      # abort, reads whatever the runner left behind, and completes normally.
      # Without the guard that late write relabels the run "failed" and the
      # operator finds no record of having stopped it.
      run = create_run(:download, :running)
      {:ok, _} = RunAbort.abort(run.id, @actor, reason: "Aborted by jo@example.com")

      TestRun.complete!(
        run.id,
        %{
          status: :failed,
          finished_at: DateTime.utc_now(),
          failed_count: 7,
          failure_summary: "7 of 1187 artifacts differ"
        },
        actor: @actor
      )

      reloaded = Ash.get!(TestRun, run.id, actor: @actor)

      assert reloaded.status == :cancelled
      assert reloaded.failure_summary == "Aborted by jo@example.com"
      # The evidence the runner did produce is still kept.
      assert reloaded.failed_count == 7
    end

    test "a late completion cannot mark an aborted run passed either" do
      run = create_run(:conformance, :running)
      {:ok, _} = RunAbort.abort(run.id, @actor)

      TestRun.complete!(
        run.id,
        %{status: :passed, finished_at: DateTime.utc_now()},
        actor: @actor
      )

      assert Ash.get!(TestRun, run.id, actor: @actor).status == :cancelled
    end
  end

  describe "queued jobs" do
    test "the run's not-yet-executing jobs are cancelled" do
      run = create_run(:download, :running)

      Oban.Testing.with_testing_mode(:manual, fn ->
        {:ok, job} =
          %{"run_id" => run.id, "test_type" => "download"}
          |> TestWorker.new()
          |> Oban.insert()

        {:ok, _} = RunAbort.abort(run.id, @actor)

        assert ObanRepo.one(from(j in Oban.Job, where: j.id == ^job.id, select: j.state)) ==
                 "cancelled"
      end)
    end

    test "another run's queued job is left alone" do
      run = create_run(:download, :running)
      other = create_run(:load, :pending)

      Oban.Testing.with_testing_mode(:manual, fn ->
        {:ok, job} =
          %{"run_id" => other.id, "test_type" => "load"}
          |> TestWorker.new()
          |> Oban.insert()

        {:ok, _} = RunAbort.abort(run.id, @actor)

        assert ObanRepo.one(from(j in Oban.Job, where: j.id == ^job.id, select: j.state)) ==
                 "available"
      end)
    end
  end

  describe "the worker signal" do
    test "reaches a process waiting on the run's abort topic" do
      # The executing worker is blocked in a receive loop draining the
      # runner's output; the abort lands there as a plain message.
      run = create_run(:download, :running)
      Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, RunAbort.topic(run.id))

      {:ok, _} = RunAbort.abort(run.id, @actor)

      assert_receive {:abort_run, run_id}, 1_000
      assert run_id == run.id
    end

    test "the topic is per run, so one abort cannot stop another run" do
      run = create_run(:download, :running)
      other = create_run(:load, :running)

      Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, RunAbort.topic(other.id))

      {:ok, _} = RunAbort.abort(run.id, @actor)

      refute_receive {:abort_run, _}, 200
    end
  end

  describe "abort_current/3 and abort_queued/3" do
    test "abort_current stops the run that is executing" do
      running = create_run(:download, :running)

      assert {:ok, %{id: id, status: :cancelled}} = RunAbort.abort_current(:download, @actor)
      assert id == running.id
    end

    test "abort_current leaves QUEUED runs alone" do
      queued = create_run(:download, :pending)
      create_run(:download, :running)

      {:ok, _} = RunAbort.abort_current(:download, @actor)

      assert Ash.get!(TestRun, queued.id, actor: @actor).status == :pending
    end

    test "abort_current with nothing running says so rather than guessing" do
      create_run(:download, :pending)

      assert {:error, :none_running} = RunAbort.abort_current(:download, @actor)
    end

    test "abort_queued cancels every waiting run and reports how many" do
      a = create_run(:load, :pending)
      b = create_run(:load, :pending)

      assert {:ok, 2} = RunAbort.abort_queued(:load, @actor)
      assert Ash.get!(TestRun, a.id, actor: @actor).status == :cancelled
      assert Ash.get!(TestRun, b.id, actor: @actor).status == :cancelled
    end

    test "abort_queued does NOT touch the run in flight" do
      # Clearing a queue and killing a running test are different decisions.
      running = create_run(:load, :running)

      assert {:ok, 0} = RunAbort.abort_queued(:load, @actor)
      assert Ash.get!(TestRun, running.id, actor: @actor).status == :running
    end

    test "both are scoped to one run type" do
      other = create_run(:system, :running)
      create_run(:download, :running)

      {:ok, _} = RunAbort.abort_current(:download, @actor)
      {:ok, _} = RunAbort.abort_queued(:download, @actor)

      assert Ash.get!(TestRun, other.id, actor: @actor).status == :running
    end
  end

  describe "abortable_by_type/1" do
    test "reports what each run type currently has in flight and waiting" do
      running = create_run(:download, :running)
      create_run(:download, :pending)
      create_run(:download, :pending)
      create_run(:load, :running)

      counts = RunAbort.abortable_by_type(@actor)

      assert counts[:download] == %{running: running.id, queued: 2}
      assert counts[:load].running
      assert counts[:load].queued == 0
      assert counts[:system] == %{running: nil, queued: 0}
      assert counts[:conformance] == %{running: nil, queued: 0}
    end

    test "a finished run counts for nothing" do
      run = create_run(:download, :running)

      TestRun.complete!(run.id, %{status: :passed, finished_at: DateTime.utc_now()},
        actor: @actor
      )

      assert RunAbort.abortable_by_type(@actor)[:download] == %{running: nil, queued: 0}
    end
  end
end
