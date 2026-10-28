defmodule AlterneraProxy.Observatory.InstanceQueuePinningTest do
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

  alias AlterneraProxy.Observatory
  alias AlterneraProxy.Observatory.RestartWorker
  alias AlterneraProxy.Observatory.TestWorker

  describe "instance_queue/0" do
    test "is derived from the instance identity" do
      assert Observatory.instance_queue() ==
               "observatory_instance_" <> AlterneraProxy.InstanceIdentity.id()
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

    # The VM restart is the one hop with no in-memory state: whatever is not
    # written into the TestWorker job is lost. RestartWorker used to forward
    # only the load-test keys, so a scheduled conformance run that took the
    # self-update path restarted into the DEFAULT suite (its TestRun row
    # still naming the requested one) and a file-subset system run ran
    # every file.
    test "forwards the whole run configuration into the TestWorker job" do
      run_id = Ash.UUID.generate()

      args = %{
        "run_id" => run_id,
        "test_type" => "conformance",
        "suite" => "autobahn-server",
        "suites" => ["autobahn-server", "h2spec-reverse"],
        "sections" => ["http2/5.1"],
        "cases" => ["http2/5.1/2"],
        "exclude_cases" => ["http2/6.9/1"],
        "test_files" => ["system_test/proxy_flow_test.exs"],
        "protocol" => "https",
        "protocols" => ["http"],
        "payloads" => ["small"],
        "scenarios" => ["s1"],
        "warmup" => 1,
        "multiplier" => 2,
        # Not run configuration — must not travel.
        "trigger" => "scheduled",
        "schedule_id" => Ash.UUID.generate()
      }

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, job} = args |> RestartWorker.test_worker_job() |> Oban.insert()

        assert job.worker == "AlterneraProxy.Observatory.TestWorker"
        assert job.queue == Observatory.instance_queue()

        expected =
          args
          |> Map.take(Observatory.run_config_keys())
          |> Map.merge(%{"run_id" => run_id, "test_type" => "conformance"})

        assert job.args == expected
        refute Map.has_key?(job.args, "trigger")
        refute Map.has_key?(job.args, "schedule_id")
      end)
    end

    test "every key PullWorker hands over survives the restart" do
      # PullWorker builds RestartWorker's args from Observatory.run_config_keys/0
      # and RestartWorker forwards the same list, so nothing can be dropped
      # between the two. Pin the list's contents: a key TestWorker reads but
      # this list lacks would vanish at the restart hop.
      keys = Observatory.run_config_keys()

      for key <-
            ~w(protocols payloads methods warmup scenarios multiplier test_files suite suites sections cases exclude_cases protocol) do
        assert key in keys, "#{key} missing from Observatory.run_config_keys/0"
      end

      args =
        keys
        |> Map.new(&{&1, "value-for-#{&1}"})
        |> Map.merge(%{"run_id" => Ash.UUID.generate(), "test_type" => "system"})

      changeset = RestartWorker.test_worker_job(args)
      forwarded = Ecto.Changeset.get_field(changeset, :args)

      for key <- keys do
        assert forwarded[key] == args[key], "#{key} was dropped across the restart"
      end
    end
  end

  describe "queue overrides" do
    test "every pinned worker accepts the queue override" do
      queue = Observatory.instance_queue()

      for worker <- [TestWorker, RestartWorker, AlterneraProxy.Observatory.PullWorker] do
        changeset = worker.new(%{"run_id" => "x", "test_type" => "load"}, queue: queue)
        assert Ecto.Changeset.get_field(changeset, :queue) == queue
      end
    end
  end

  # Asks Postgres itself whether the pattern matches, so the assertion tests
  # real LIKE semantics rather than a reimplementation of them.
  defp like_matches?(pattern, value) do
    %{rows: [[result]]} =
      AlterneraProxy.ObanRepo.query!("SELECT $1::text LIKE $2::text", [value, pattern])

    result
  end
end
