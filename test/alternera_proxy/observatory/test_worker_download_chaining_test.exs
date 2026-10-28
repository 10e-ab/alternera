defmodule AlterneraProxy.Observatory.TestWorkerDownloadChainingTest do
  @moduledoc """
  Multi-protocol download batches (037): a "both" request runs one protocol
  per run, chaining the second when the first finishes.

  The load-bearing rule is that the second leg runs even when the first one
  FAILED — HTTP/1.1 and HTTP/2 are independent evidence about the proxy, and
  stopping at the first red would hide whichever leg was not exercised.
  """
  use AlterneraProxy.DataCase, async: true

  # `RunAbort.abort/3` cancels the run's Oban jobs, which reads `oban_jobs`
  # through the Oban repo — sandboxed only under this tag.
  @moduletag :use_oban_repo

  alias AlterneraProxy.Observatory.RunAbort
  alias AlterneraProxy.Observatory.TestRun
  alias AlterneraProxy.Observatory.TestWorker

  @actor AlterneraProxy.SystemActor.new()

  defp create_run(attrs \\ %{}) do
    base = %{
      type: :download,
      protocol: "http1",
      trigger: :scheduled,
      git_sha: "abc123",
      git_branch: "main",
      git_commit_message: "a commit",
      config: %{"protocol" => "both", "target_snapshot" => %{"name" => "local"}}
    }

    TestRun.create!(Map.merge(base, attrs), actor: @actor)
  end

  describe "requested_download_protocols/1" do
    test "both means both legs, in display order" do
      assert TestWorker.requested_download_protocols(%{"protocol" => "both"}) ==
               ["http1", "http2"]
    end

    test "a single protocol is a single run" do
      assert TestWorker.requested_download_protocols(%{"protocol" => "http2"}) == ["http2"]
    end

    test "an unknown or absent protocol falls back to a leg rather than running nothing" do
      assert TestWorker.requested_download_protocols(%{"protocol" => "gopher"}) == ["http1"]
      assert TestWorker.requested_download_protocols(%{}) == ["http1"]
      assert TestWorker.requested_download_protocols(%{"protocol" => []}) == ["http1"]
    end
  end

  describe "create_follow_on_download_run/3" do
    test "carries the batch's attribution onto the second leg" do
      first = create_run()

      assert {:ok, follow_on_id} =
               TestWorker.create_follow_on_download_run(first.id, "http2", @actor)

      follow_on = Ash.get!(TestRun, follow_on_id, actor: @actor)

      assert follow_on.type == :download
      assert follow_on.protocol == "http2"
      assert follow_on.trigger == first.trigger
      assert follow_on.git_sha == first.git_sha
      assert follow_on.git_commit_message == first.git_commit_message
      assert follow_on.target_id == first.target_id
      assert follow_on.config["target_snapshot"] == %{"name" => "local"}
      assert follow_on.config["protocol"] == "http2"
    end

    test "does not inherit the first leg's own results" do
      first =
        create_run(%{
          config: %{"protocol" => "both", "download" => %{"summary" => %{"total_files" => 9}}}
        })

      {:ok, follow_on_id} = TestWorker.create_follow_on_download_run(first.id, "http2", @actor)
      follow_on = Ash.get!(TestRun, follow_on_id, actor: @actor)

      refute Map.has_key?(follow_on.config, "download")
      refute Map.has_key?(follow_on.config, "follow_on_run_id")
    end

    test "links the first leg to the second so the pair is navigable" do
      first = create_run()

      {:ok, follow_on_id} = TestWorker.create_follow_on_download_run(first.id, "http2", @actor)

      reloaded = Ash.get!(TestRun, first.id, actor: @actor)
      assert reloaded.config["follow_on_run_id"] == follow_on_id
    end

    test "a FAILED first leg still gets its follow-on (FR-003)" do
      first = create_run()

      TestRun.complete!(
        first.id,
        %{status: :failed, finished_at: DateTime.utc_now(), failed_count: 3},
        actor: @actor
      )

      assert {:ok, follow_on_id} =
               TestWorker.create_follow_on_download_run(first.id, "http2", @actor)

      assert Ash.get!(TestRun, follow_on_id, actor: @actor).protocol == "http2"
    end

    test "a missing first run is an error, not a crash" do
      assert :error =
               TestWorker.create_follow_on_download_run(Ash.UUID.generate(), "http2", @actor)
    end
  end

  describe "aborting a batch" do
    test "an aborted run stops the batch — the next leg is never created" do
      # Without this the operator had to abort each remaining leg in turn as
      # the batch created them one after another.
      first = create_run()
      {:ok, _} = RunAbort.abort(first.id, @actor)

      assert TestWorker.batch_aborted?(first.id, @actor)
    end

    test "a FAILED run does not stop the batch" do
      # The remaining legs are independent evidence and the operator asked
      # for them.
      first = create_run()

      TestRun.complete!(
        first.id,
        %{status: :failed, finished_at: DateTime.utc_now(), failed_count: 3},
        actor: @actor
      )

      refute TestWorker.batch_aborted?(first.id, @actor)
    end

    test "a passed run does not stop the batch" do
      first = create_run()

      TestRun.complete!(
        first.id,
        %{status: :passed, finished_at: DateTime.utc_now()},
        actor: @actor
      )

      refute TestWorker.batch_aborted?(first.id, @actor)
    end

    test "an unknown run does not stop the batch" do
      refute TestWorker.batch_aborted?(Ash.UUID.generate(), @actor)
    end
  end
end
