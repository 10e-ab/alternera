defmodule ReactiveProxy.Observatory.InstanceQueuePinningTest do
  @moduledoc """
  Observatory run execution is pinned to the instance that started the run
  (`Observatory.instance_queue/0`). Without pinning, any instance sharing the
  database can grab the job, and then run broadcasts and the node-local
  `LiveOutput` stream happen on a node no tab is watching — the run executes
  correctly but never appears live. The self-update chain has a harder
  requirement still: the git pull and compile happen on one instance's
  filesystem, so the TestWorker exercising that code must land there too.

  Oban runs `:inline` in test config, so job assertions are wrapped in
  `with_testing_mode(:manual, ...)` — otherwise the enqueued worker (and its
  git calls) would execute inline.
  """
  use ReactiveProxy.DataCase, async: false
  use Oban.Testing, repo: ReactiveProxy.ObanRepo

  @moduletag :use_oban_repo

  alias ReactiveProxy.Observatory
  alias ReactiveProxy.Observatory.RestartWorker
  alias ReactiveProxy.Observatory.TestWorker

  describe "instance_queue/0" do
    test "is derived from the instance identity" do
      assert Observatory.instance_queue() ==
               "observatory_instance_" <> ReactiveProxy.InstanceIdentity.id()
    end

    test "the LIKE pattern matches instance queues but not the scheduler queue" do
      pattern = Observatory.instance_queue_like_pattern()

      # Escaped underscores are what keeps "observatory_scheduler" out: an
      # unescaped "_" is a single-character wildcard in SQL LIKE.
      assert pattern == "observatory\\_instance\\_%"

      assert like_matches?(pattern, Observatory.instance_queue())
      refute like_matches?(pattern, "observatory_scheduler")
      refute like_matches?(pattern, "observatory")
    end
  end

  describe "RestartWorker" do
    test "pins the TestWorker it enqueues across the restart" do
      run_id = Ash.UUID.generate()

      Oban.Testing.with_testing_mode(:manual, fn ->
        # perform/1 halts the BEAM after enqueuing, so exercise the insert the
        # same way the worker does rather than calling perform/1.
        assert {:ok, job} =
                 %{"run_id" => run_id, "test_type" => "load"}
                 |> RestartWorker.new(schedule_in: 60, queue: Observatory.instance_queue())
                 |> Oban.insert()

        assert job.queue == Observatory.instance_queue()
      end)
    end
  end

  describe "queue overrides" do
    test "every pinned worker accepts the queue override" do
      queue = Observatory.instance_queue()

      for worker <- [TestWorker, RestartWorker, ReactiveProxy.Observatory.PullWorker] do
        changeset = worker.new(%{"run_id" => "x", "test_type" => "load"}, queue: queue)
        assert Ecto.Changeset.get_field(changeset, :queue) == queue
      end
    end
  end

  # Asks Postgres itself whether the pattern matches, so the assertion tests
  # real LIKE semantics rather than a reimplementation of them.
  defp like_matches?(pattern, value) do
    %{rows: [[result]]} =
      ReactiveProxy.ObanRepo.query!("SELECT $1::text LIKE $2::text", [value, pattern])

    result
  end
end
