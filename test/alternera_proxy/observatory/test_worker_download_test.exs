defmodule AlterneraProxy.Observatory.TestWorkerDownloadTest do
  @moduledoc """
  `TestWorker.process_download_report/3` — the report → `TestResult` rows →
  run outcome path for download runs (037), without the runner script.

  Pins the contract in
  specs/037-observatory-download-runs/contracts/download_report.md:

  - counts come from `summary`, never from `length(failures)`;
  - one `TestResult` per FAILING artifact and none for the ~1200 that
    matched;
  - `:passed` / `:failed` / `:error` are three distinct outcomes — a run that
    could not produce a comparison must never read as corruption (FR-018);
  - a report we cannot trust (wrong schema, wrong protocol) is an error
    rather than a guess.
  """
  # async: false — the disagreement test raises a module log level, which is global.
  use AlterneraProxy.DataCase, async: false

  import ExUnit.CaptureLog

  require Ash.Query

  alias AlterneraProxy.Observatory.TestResult
  alias AlterneraProxy.Observatory.TestRun
  alias AlterneraProxy.Observatory.TestWorker

  @actor AlterneraProxy.SystemActor.new()

  defp fixture(name) do
    Path.join(["test", "fixtures", "download", name])
    |> File.read!()
    |> Jason.decode!()
  end

  defp create_run(attrs \\ %{}) do
    base = %{
      type: :download,
      protocol: "http1",
      trigger: :manual,
      git_sha: "abc123",
      git_branch: "main",
      config: %{"protocol" => "http1"}
    }

    TestRun.create!(Map.merge(base, attrs), actor: @actor)
  end

  defp results(run) do
    TestResult
    |> Ash.Query.filter(test_run_id == ^run.id)
    |> Ash.read!(actor: @actor)
  end

  describe "a passing report" do
    setup do
      run = create_run()
      %{run: run, outcome: TestWorker.process_download_report(run, fixture("pass.json"), @actor)}
    end

    test "is a passed run", %{outcome: outcome} do
      assert outcome.status == :passed
      assert outcome.failure_summary == nil
    end

    test "counts every compared artifact, from the summary", %{outcome: outcome} do
      assert outcome.counts.total == 1187
      assert outcome.counts.passed == 1187
      assert outcome.counts.failed == 0
      # A download run skips nothing: every artifact is either compared or
      # excluded by name before the comparison starts.
      assert outcome.counts.skipped == 0
    end

    test "carries the figures the download tab shows", %{outcome: outcome} do
      assert outcome.download["summary"]["total_bytes"] == 41_903_221
      assert outcome.download["performance"]["overhead_pct"] == 18.7
      assert outcome.download["performance"]["direct_duration_ms"] == 41_220
      assert "_remote.repositories" in outcome.download["excluded_patterns"]
    end

    test "stores no result rows — 1187 passing artifacts are a count, not rows", %{run: run} do
      assert results(run) == []
    end
  end

  describe "a report with differing artifacts" do
    setup do
      run = create_run()
      %{run: run, outcome: TestWorker.process_download_report(run, fixture("fail.json"), @actor)}
    end

    test "is a failed run, not an error", %{outcome: outcome} do
      assert outcome.status == :failed
      assert outcome.failure_summary =~ "3"
      assert outcome.failure_summary =~ "1187"
    end

    test "counts the failures from the summary's three classes", %{outcome: outcome} do
      assert outcome.counts.total == 1187
      assert outcome.counts.passed == 1184
      assert outcome.counts.failed == 3
    end

    test "stores one row per failing artifact, naming the artifact", %{run: run} do
      rows = results(run)
      assert length(rows) == 3
      assert Enum.all?(rows, &(&1.status == :fail))

      paths = Enum.map(rows, & &1.test_file)
      assert "org/jruby/jruby-complete/9.4.5.0/jruby-complete-9.4.5.0.jar" in paths
      assert "org/joda/joda-time/2.12.5/joda-time-2.12.5.pom" in paths
      assert "org/example/ghost/1.0/ghost-1.0.jar" in paths
    end

    test "each row carries its reason and both hashes", %{run: run} do
      rows = Map.new(results(run), &{&1.test_file, &1})

      mismatch = rows["org/jruby/jruby-complete/9.4.5.0/jruby-complete-9.4.5.0.jar"]
      assert mismatch.test_name == "hash_mismatch"
      assert mismatch.error_message =~ "9f2c1d4e"
      assert mismatch.error_message =~ "1ab49e8c"

      missing = rows["org/joda/joda-time/2.12.5/joda-time-2.12.5.pom"]
      assert missing.test_name == "missing"
      assert missing.error_message =~ "aaaa1d4e"
      # The absent side must read as absent, not as an empty hash.
      assert missing.error_message =~ "—"

      unexpected = rows["org/example/ghost/1.0/ghost-1.0.jar"]
      assert unexpected.test_name == "unexpected"
      assert unexpected.error_message =~ "bbbb9e8c"
    end
  end

  describe "a report from a run that could not compare (FR-018)" do
    setup do
      run = create_run()
      %{run: run, outcome: TestWorker.process_download_report(run, fixture("error.json"), @actor)}
    end

    test "is an error, never a pass and never corruption", %{outcome: outcome} do
      assert outcome.status == :error
      refute outcome.status == :failed
    end

    test "reports the runner's own reason", %{outcome: outcome} do
      assert outcome.failure_summary =~ "Could not transfer artifact"
    end

    test "stores no failure rows", %{run: run} do
      assert results(run) == []
    end
  end

  describe "reports that cannot be trusted" do
    test "an unknown schema is an error rather than a guess" do
      run = create_run()
      report = Map.put(fixture("pass.json"), "schema", 2)

      outcome = TestWorker.process_download_report(run, report, @actor)

      assert outcome.status == :error
      assert outcome.failure_summary =~ "schema"
    end

    test "a report for another protocol is an error, not somebody else's verdict" do
      # The worker finds reports by directory scan; picking up the http2
      # report for an http1 run would silently attribute the wrong result.
      run = create_run(%{protocol: "http2"})

      outcome = TestWorker.process_download_report(run, fixture("pass.json"), @actor)

      assert outcome.status == :error
      assert outcome.failure_summary =~ "protocol"
    end

    test "a summary that disagrees with the failure list is logged loudly" do
      # The test env runs at `level: :none`; raise it for this module only so
      # the error reaches the capture handler without unmuting the suite.
      Logger.put_module_level(TestWorker, :error)
      on_exit(fn -> Logger.delete_module_level(TestWorker) end)

      run = create_run()
      report = put_in(fixture("fail.json"), ["summary", "missing_files"], 9)

      log =
        capture_log(fn ->
          outcome = TestWorker.process_download_report(run, report, @actor)
          # The summary stays authoritative for the counts.
          assert outcome.counts.failed == 11
        end)

      assert log =~ "disagree"
    end
  end
end
