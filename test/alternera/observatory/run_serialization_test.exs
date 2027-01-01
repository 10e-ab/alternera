defmodule Alternera.Observatory.RunSerializationTest do
  @moduledoc """
  Only one Observatory run executes at a time, whatever its type.

  Oban's per-queue concurrency does not give this for free: manual triggers
  are pinned to the instance's own queue while scheduled runs ride the shared
  one, so a manual download run would otherwise start on top of a running
  scheduled system-test sweep — and the two then fight over the same proxy,
  test API and tenant settings.

  A run that has to wait stays `:pending` with its job snoozed. That is the
  state the operator sees as queued, and the janitor must leave it alone.
  """
  # async, grouped: runs and `oban_jobs` rows sit in this test's private
  # sandbox, so no other test sees them. What stays shared is the global
  # `observatory:runs` topic, and the `:observatory` group keeps the modules
  # that broadcast on it or watch it from running at the same time. A
  # broadcast from outside the group (the async TestWorker tests) names a run
  # this sandbox cannot read, which the page answers with a reload of its own
  # list.
  use Alternera.DataCase, async: true, group: :observatory

  # Aborts and the stuck-run janitor cancel Oban jobs through the Oban repo,
  # sandboxed only under this tag. `perform_job` runs the worker in the test
  # process, so a private checkout covers it.
  @moduletag :use_oban_repo
  use Oban.Testing, repo: Alternera.ObanRepo

  @moduletag :use_oban_repo

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Alternera.Observatory.RunAbort
  alias Alternera.Observatory.StuckRunCleanupWorker
  alias Alternera.Observatory.Target
  alias Alternera.Observatory.TestRun
  alias Alternera.Observatory.TestWorker
  alias Ecto.Adapters.SQL.Sandbox

  @actor Alternera.SystemActor.new()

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

  describe "TestWorker.perform/1 gate" do
    test "a run waits — snoozes — while another run of ANOTHER type executes" do
      create_run(:system, :running)
      queued = create_run(:download, :pending)

      assert {:snooze, seconds} =
               perform_job(TestWorker, %{"run_id" => queued.id, "test_type" => "download"})

      assert is_integer(seconds) and seconds > 0

      # Still queued, not failed and not started.
      assert Ash.get!(TestRun, queued.id, actor: @actor).status == :pending
    end

    test "a run waits while another run of the SAME type executes" do
      create_run(:download, :running)
      queued = create_run(:download, :pending)

      assert {:snooze, _} =
               perform_job(TestWorker, %{"run_id" => queued.id, "test_type" => "download"})
    end

    test "a run that was aborted while queued is skipped, never resurrected" do
      # Its job may already have been cancelled, but one that slips through
      # must not start a run the operator stopped.
      queued = create_run(:download, :pending)
      {:ok, _} = RunAbort.abort(queued.id, @actor)

      assert :ok = perform_job(TestWorker, %{"run_id" => queued.id, "test_type" => "download"})

      assert Ash.get!(TestRun, queued.id, actor: @actor).status == :cancelled
    end

    test "with nothing else running the gate lets the run through" do
      # It proceeds past the gate and fails on its own prerequisites, which is
      # the point: it was not held back. The run names a target with no API
      # key so that failure is immediate; left to the seeded local target it
      # polled the developer's live server on :4000 with the checkout's real
      # key — and waited out the whole health window when none was running.
      {:ok, target} =
        Target
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "keyless-#{System.unique_integer([:positive])}",
            proxy_host: "127.0.0.1",
            phoenix_host: "127.0.0.1"
          },
          actor: @actor
        )
        |> Ash.create()

      run =
        TestRun.create!(
          %{
            type: :download,
            protocol: "http1",
            trigger: :manual,
            git_sha: "abc",
            git_branch: "main",
            target_id: target.id
          },
          actor: @actor
        )

      {result, _log} =
        with_log(fn ->
          perform_job(TestWorker, %{"run_id" => run.id, "test_type" => "download"})
        end)

      refute match?({:snooze, _}, result)

      # The gate had started it before the check that failed.
      finished = Ash.get!(TestRun, run.id, actor: @actor)
      assert finished.status == :error
      assert finished.started_at
    end

    test "of two waiting runs that ask together, one gets the slot" do
      first = create_run(:load, :pending)
      second = create_run(:conformance, :pending)

      outcomes =
        [first, second]
        |> Task.async_stream(&TestRun.claim(&1.id), timeout: :infinity)
        |> Enum.map(fn {:ok, outcome} -> outcome end)

      assert Enum.sort(outcomes) == [:busy, :claimed]
    end

    test "a run that has passed the gate holds the others back before its suite starts" do
      claimed = create_run(:load, :pending)
      waiting = create_run(:conformance, :pending)

      assert :claimed = TestRun.claim(claimed.id)

      assert {:snooze, _} =
               perform_job(TestWorker, %{"run_id" => waiting.id, "test_type" => "conformance"})

      TestRun.complete!(claimed.id, %{status: :passed}, actor: @actor)
      assert :claimed = TestRun.claim(waiting.id)
    end

    test "a run deleted while it waited is dropped, not asked about for ever" do
      run = create_run(:load, :pending)
      Ash.destroy!(run, actor: @actor)

      assert :ok = perform_job(TestWorker, %{"run_id" => run.id, "test_type" => "load"})
    end

    test "a claim never restarts a finished run" do
      run = create_run(:load, :running)
      {:ok, _} = RunAbort.abort(run.id, @actor)

      assert :finished = TestRun.claim(run.id)
      assert Ash.get!(TestRun, run.id, actor: @actor).status == :cancelled
    end
  end

  describe "the pre-run check, with the slot held" do
    defp run_against(attrs) do
      target =
        Target
        |> Ash.Changeset.for_create(
          :create,
          Map.merge(
            %{
              name: "keyed-#{System.unique_integer([:positive])}",
              proxy_host: "127.0.0.1",
              load_api_key: "load-key"
            },
            attrs
          ),
          actor: @actor
        )
        |> Ash.create!()

      TestRun.create!(
        %{
          type: :load,
          trigger: :manual,
          git_sha: "abc",
          git_branch: "main",
          target_id: target.id
        },
        actor: @actor
      )
    end

    test "a check that crashes closes the run and frees the slot" do
      # Not a host a URL can hold: the HTTP client exits on it.
      run = run_against(%{phoenix_host: "bad host"})

      assert {:error, {:crashed, _}} =
               perform_job(TestWorker, %{"run_id" => run.id, "test_type" => "load"})

      assert Ash.get!(TestRun, run.id, actor: @actor).status == :error
      assert :claimed = TestRun.claim(create_run(:system, :pending).id)
    end

    test "an abort during the health check keeps the suite from starting" do
      test_pid = self()
      {:ok, server} = TestServer.start(scheme: :http)
      uri = server |> TestServer.url() |> URI.parse()
      run = run_against(%{phoenix_host: "127.0.0.1", phoenix_port: uri.port})

      TestServer.add(server, "/api/system/health",
        to: fn conn ->
          Sandbox.allow(Alternera.Repo, test_pid, self())
          Sandbox.allow(Alternera.ObanRepo, test_pid, self())
          {:ok, _} = RunAbort.abort(run.id, @actor)
          Plug.Conn.send_resp(conn, 200, "")
        end
      )

      TestServer.add(server, "/api/test/metrics/report",
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "") end
      )

      assert :ok = perform_job(TestWorker, %{"run_id" => run.id, "test_type" => "load"})
      assert Ash.get!(TestRun, run.id, actor: @actor).status == :cancelled
    end
  end

  describe "the janitor and queued runs" do
    setup do
      # Older than the 5-minute pending timeout.
      long_ago = DateTime.add(DateTime.utc_now(), -30, :minute)
      %{long_ago: long_ago}
    end

    defp age_run(run, at) do
      Alternera.Repo.update_all(
        from(r in "observatory_test_runs",
          where: r.id == type(^run.id, Ecto.UUID),
          update: [set: [inserted_at: ^at]]
        ),
        []
      )

      run
    end

    test "a run waiting its turn is spared, however long it waits", %{long_ago: long_ago} do
      create_run(:system, :running)
      queued = create_run(:download, :pending) |> age_run(long_ago)

      # The gate stamps the marker as it snoozes.
      assert {:snooze, _} =
               perform_job(TestWorker, %{"run_id" => queued.id, "test_type" => "download"})

      Oban.Testing.with_testing_mode(:manual, fn -> perform_job(StuckRunCleanupWorker, %{}) end)

      # Failing this would kill exactly the runs the queue is working through.
      assert Ash.get!(TestRun, queued.id, actor: @actor).status == :pending
    end

    test "a run marked queued with nothing running is stuck after all", %{long_ago: long_ago} do
      # The exemption is narrow on purpose: nothing is executing, so this run
      # is not waiting for anything.
      queued = create_run(:download, :pending) |> age_run(long_ago)
      TestRun.mark_queued!(queued.id, %{}, actor: @actor)

      Oban.Testing.with_testing_mode(:manual, fn -> perform_job(StuckRunCleanupWorker, %{}) end)

      assert Ash.get!(TestRun, queued.id, actor: @actor).status == :failed
    end

    test "a queued run is spared in the gap after another run finished", %{long_ago: long_ago} do
      # The slot is free, but the waiting job asks again only when its snooze
      # ends. Closed without a `finished_at`, as a run is when its result
      # could not be recorded.
      finished = create_run(:conformance, :running)
      queued = create_run(:load, :pending) |> age_run(long_ago)
      TestRun.mark_queued!(queued.id, %{}, actor: @actor)
      TestRun.complete!(finished.id, %{status: :error}, actor: @actor)

      Oban.Testing.with_testing_mode(:manual, fn -> perform_job(StuckRunCleanupWorker, %{}) end)

      assert Ash.get!(TestRun, queued.id, actor: @actor).status == :pending
      assert :claimed = TestRun.claim(queued.id)
    end

    test "a queued run that leaves a free slot unused is failed", %{long_ago: long_ago} do
      finished = create_run(:conformance, :running)
      queued = create_run(:load, :pending) |> age_run(long_ago)
      TestRun.mark_queued!(queued.id, %{}, actor: @actor)
      TestRun.complete!(finished.id, %{status: :passed}, actor: @actor)

      Alternera.Repo.update_all(
        from(r in "observatory_test_runs",
          where: r.id == type(^finished.id, Ecto.UUID),
          update: [set: [updated_at: ^DateTime.add(DateTime.utc_now(), -6, :minute)]]
        ),
        []
      )

      Oban.Testing.with_testing_mode(:manual, fn -> perform_job(StuckRunCleanupWorker, %{}) end)

      assert Ash.get!(TestRun, queued.id, actor: @actor).status == :failed
    end

    test "failing a run that never started does not spare a queued one", %{long_ago: long_ago} do
      # It never held the slot, so the slot did not just come free.
      never_started = create_run(:download, :pending)
      TestRun.fail_stuck!(never_started.id, %{}, actor: @actor)
      queued = create_run(:load, :pending) |> age_run(long_ago)
      TestRun.mark_queued!(queued.id, %{}, actor: @actor)

      Oban.Testing.with_testing_mode(:manual, fn -> perform_job(StuckRunCleanupWorker, %{}) end)

      assert Ash.get!(TestRun, queued.id, actor: @actor).status == :failed
    end

    test "an ordinary stale pending run is still failed", %{long_ago: long_ago} do
      orphan = create_run(:download, :pending) |> age_run(long_ago)

      Oban.Testing.with_testing_mode(:manual, fn -> perform_job(StuckRunCleanupWorker, %{}) end)

      assert Ash.get!(TestRun, orphan.id, actor: @actor).status == :failed
    end
  end

  describe "aborting a load batch" do
    test "the batch parent is what an abort resolves to" do
      # The parent is STARTED for the batch's duration, so it is the earliest
      # running load run — otherwise "abort the running load test" hit one
      # child while the parent carried on to the next protocol.
      parent = create_run(:load, :running)
      child = create_run(:load, :running)

      assert {:ok, aborted} = RunAbort.abort_current(:load, @actor)
      assert aborted.id == parent.id
      assert Ash.get!(TestRun, child.id, actor: @actor).status == :running
    end

    test "an aborted parent stops the batch" do
      parent = create_run(:load, :running)
      {:ok, _} = RunAbort.abort(parent.id, @actor)

      assert TestWorker.batch_aborted?(parent.id, @actor)
    end

    test "the abort signal reaches a process streaming a CHILD of the batch" do
      # The child's port lives in the same worker process; it subscribes to
      # the parent's topic too so the tier running right now is killed, rather
      # than the abort taking effect only after it finishes.
      parent = create_run(:load, :running)
      Phoenix.PubSub.subscribe(Alternera.PubSub, RunAbort.topic(parent.id))

      {:ok, _} = RunAbort.abort(parent.id, @actor)

      assert_receive {:abort_run, id}, 1_000
      assert id == parent.id
    end
  end
end
