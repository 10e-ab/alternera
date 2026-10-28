defmodule AlterneraProxy.Observatory.TestWorkerConformanceTest do
  @moduledoc """
  `TestWorker.process_conformance_report/3` — the report → `TestResult`
  rows → run outcome path for conformance runs, without the runner script:

  - one `TestResult` per case (`test_file` = case id, `test_name` = title,
    detail in `error_message`);
  - status: `:passed` when nothing failed, `:failed` when something did
    (a dashboard, not a gate), `:error` when the suite could not run;
  - the diff against the previous completed run of the same suite AND
    target AND case selection — new failures / fixed cases — and `nil`
    when there is none;
  - the runner environment a per-run case selection turns into.
  """
  use AlterneraProxy.DataCase, async: true

  require Ash.Query

  alias AlterneraProxy.Observatory.TestResult
  alias AlterneraProxy.Observatory.TestRun
  alias AlterneraProxy.Observatory.TestWorker

  @actor AlterneraProxy.SystemActor.new()

  defp create_run(attrs \\ %{}) do
    target_name = Map.get(attrs, :target_name, "local-#{System.unique_integer([:positive])}")

    config =
      %{"suite" => "h2spec-reverse", "target_snapshot" => %{"name" => target_name}}
      |> Map.merge(Map.get(attrs, :config, %{}))

    base = %{
      type: :conformance,
      protocol: "h2spec-reverse",
      trigger: :manual,
      git_sha: "abc123",
      git_branch: "main",
      config: config
    }

    TestRun.create!(
      base |> Map.merge(attrs) |> Map.drop([:target_name]) |> Map.put(:config, config),
      actor: @actor
    )
  end

  defp complete_run(run, status, failed_ids) do
    Enum.each(failed_ids, fn id ->
      TestResult.create!(%{test_run_id: run.id, test_file: id, status: :fail}, actor: @actor)
    end)

    TestRun.complete!(
      run.id,
      %{status: status, finished_at: DateTime.utc_now(), failed_count: length(failed_ids)},
      actor: @actor
    )
  end

  defp case_json(id, status, extra \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "section" => id |> String.split("/") |> Enum.drop(-1) |> Enum.join("/"),
        "title" => "case #{id}",
        "status" => status,
        "detail" => nil,
        "duration_ms" => 3
      },
      extra
    )
  end

  defp report(cases, extra \\ %{}) do
    Map.merge(
      %{
        "schema" => 1,
        "suite" => "h2spec-reverse",
        "status" => "completed",
        "error" => nil,
        "total" => length(cases),
        "passed" => Enum.count(cases, &(&1["status"] == "pass")),
        "failed" => Enum.count(cases, &(&1["status"] == "fail")),
        "skipped" => Enum.count(cases, &(&1["status"] == "skip")),
        "cases" => cases
      },
      extra
    )
  end

  describe "create_follow_on_conformance_run/3" do
    test "copies the batch's attribution, swaps the suite and drops the first run's outcome" do
      first =
        create_run(%{
          trigger: :scheduled,
          config: %{
            "suites" => ["h2spec-reverse", "testssl-reverse"],
            "triggered_by" => %{"via" => "dashboard"}
          }
        })

      # The first run finished before the follow-on exists, so its config
      # already carries its own diff/selection.
      TestRun.complete!(
        first.id,
        %{
          status: :failed,
          finished_at: DateTime.utc_now(),
          config:
            first.config
            |> Map.put("diff", %{"new_failures" => ["http2/5.1/2"]})
            |> Map.put("selection", %{})
        },
        actor: @actor
      )

      assert {:ok, follow_on_id} =
               TestWorker.create_follow_on_conformance_run(first.id, "testssl-reverse", @actor)

      follow_on = Ash.get!(TestRun, follow_on_id, actor: @actor)

      assert follow_on.type == :conformance
      assert follow_on.protocol == "testssl-reverse"
      assert follow_on.status == :pending
      assert follow_on.trigger == :scheduled
      assert follow_on.git_sha == "abc123"
      assert follow_on.git_branch == "main"
      assert follow_on.config["suite"] == "testssl-reverse"
      assert follow_on.config["suites"] == ["h2spec-reverse", "testssl-reverse"]
      assert follow_on.config["triggered_by"] == %{"via" => "dashboard"}
      assert follow_on.config["target_snapshot"] == first.config["target_snapshot"]
      refute Map.has_key?(follow_on.config, "diff")
      refute Map.has_key?(follow_on.config, "selection")
    end

    test "a missing first run is an error, not a crash" do
      assert :error =
               TestWorker.create_follow_on_conformance_run(
                 Ash.UUID.generate(),
                 "h2spec-reverse",
                 @actor
               )
    end
  end

  test "stores one TestResult per case with id/title/detail" do
    run = create_run()

    cases = [
      case_json("generic/1/1", "pass"),
      case_json("http2/5.1/2", "fail", %{
        "title" => "idle: Sends a RST_STREAM frame",
        "detail" => "expected GOAWAY | got Timeout",
        "duration_ms" => 3004
      }),
      case_json("http2/6.9.2/2", "skip")
    ]

    result = TestWorker.process_conformance_report(run, report(cases), @actor)

    assert result.status == :failed
    assert result.counts == %{total: 3, passed: 1, failed: 1, skipped: 1}
    assert result.failure_summary == "1 failing case(s)"

    {:ok, rows} =
      TestResult
      |> Ash.Query.filter(test_run_id == ^run.id)
      |> Ash.read(actor: @actor)

    by_id = Map.new(rows, &{&1.test_file, &1})

    assert by_id["generic/1/1"].status == :pass
    assert by_id["http2/6.9.2/2"].status == :skip

    failed = by_id["http2/5.1/2"]
    assert failed.status == :fail
    assert failed.test_name == "idle: Sends a RST_STREAM frame"
    assert failed.error_message == "expected GOAWAY | got Timeout"
    assert failed.duration_us == 3_004_000
  end

  test "all-pass report is :passed with no failure summary and no diff without history" do
    run = create_run()

    result =
      TestWorker.process_conformance_report(run, report([case_json("a/1/1", "pass")]), @actor)

    assert result.status == :passed
    assert result.failure_summary == nil
    assert result.diff == nil
  end

  test "diffs the failing set against the previous run of the same suite and target" do
    target = "target-#{System.unique_integer([:positive])}"

    previous = create_run(%{target_name: target})
    complete_run(previous, :failed, ["http2/5.1/1", "http2/5.1/2", "http2/6.9/2"])

    # Same suite, OTHER target: must not be picked as the baseline.
    other_target = create_run(%{target_name: "elsewhere"})
    complete_run(other_target, :failed, ["zzz/1/1"])

    current = create_run(%{target_name: target})

    cases = [
      case_json("http2/5.1/1", "fail"),
      case_json("http2/5.1/2", "pass"),
      case_json("http2/6.9/2", "pass"),
      case_json("http2/8.1/1", "fail")
    ]

    result = TestWorker.process_conformance_report(current, report(cases), @actor)

    assert result.diff == %{
             "previous_run_id" => previous.id,
             "previous_failed_count" => 3,
             "new_failures" => ["http2/8.1/1"],
             "fixed" => ["http2/5.1/2", "http2/6.9/2"]
           }

    assert result.failure_summary == "2 failing case(s) (+1 new, +2 fixed)"
  end

  test "unchanged failing set is reported as such" do
    target = "target-#{System.unique_integer([:positive])}"
    previous = create_run(%{target_name: target})
    complete_run(previous, :failed, ["http2/5.1/1"])

    current = create_run(%{target_name: target})

    result =
      TestWorker.process_conformance_report(
        current,
        report([case_json("http2/5.1/1", "fail")]),
        @actor
      )

    assert result.diff["new_failures"] == []
    assert result.diff["fixed"] == []
    assert result.failure_summary == "1 failing case(s) (unchanged)"
  end

  describe "case selection" do
    test "a full report records an empty selection" do
      run = create_run()

      processed =
        TestWorker.process_conformance_report(run, report([case_json("a/1/1", "pass")]), @actor)

      assert processed.selection == %{"cases" => [], "exclude" => []}
    end

    test "the selection is normalised and sorted so equal selections compare equal" do
      run = create_run()

      processed =
        TestWorker.process_conformance_report(
          run,
          report([case_json("a/1/1", "pass")], %{
            "selection" => %{"cases" => ["6.*", "1.*"], "exclude" => ["9.*"]}
          }),
          @actor
        )

      assert processed.selection == %{"cases" => ["1.*", "6.*"], "exclude" => ["9.*"]}
    end

    test "a subset run is NOT diffed against a full run" do
      previous = create_run(%{target_name: "same"})
      complete_run(previous, :failed, ["a/1/1", "a/1/2"])

      subset =
        create_run(%{target_name: "same", config: %{"selection" => %{"cases" => ["a/*"]}}})

      processed =
        TestWorker.process_conformance_report(
          subset,
          report([case_json("a/1/1", "fail")], %{"selection" => %{"cases" => ["a/*"]}}),
          @actor
        )

      # Without this, "a/1/2" — never executed — would be reported as fixed.
      assert processed.diff == nil
    end

    test "a subset run IS diffed against the previous run of the same subset" do
      selection = %{"cases" => ["a/*"], "exclude" => []}
      previous = create_run(%{target_name: "same", config: %{"selection" => selection}})
      complete_run(previous, :failed, ["a/1/1"])

      current = create_run(%{target_name: "same", config: %{"selection" => selection}})

      processed =
        TestWorker.process_conformance_report(
          current,
          report([case_json("a/1/1", "pass"), case_json("a/1/2", "fail")], %{
            "selection" => selection
          }),
          @actor
        )

      assert processed.diff["previous_run_id"] == previous.id
      assert processed.diff["new_failures"] == ["a/1/2"]
      assert processed.diff["fixed"] == ["a/1/1"]
    end

    test "a full run skips past an interleaved subset run to the previous full one" do
      full_previous = create_run(%{target_name: "same"})
      complete_run(full_previous, :failed, ["a/1/1"])

      subset =
        create_run(%{target_name: "same", config: %{"selection" => %{"cases" => ["b/*"]}}})

      complete_run(subset, :failed, ["b/1/1"])

      current = create_run(%{target_name: "same"})

      processed =
        TestWorker.process_conformance_report(
          current,
          report([case_json("a/1/1", "fail")]),
          @actor
        )

      assert processed.diff["previous_run_id"] == full_previous.id
      assert processed.diff["new_failures"] == []
      assert processed.diff["fixed"] == []
    end
  end

  describe "runner environment" do
    test "no selection means no case variables at all" do
      assert TestWorker.conformance_env(%{}) == []
    end

    test "sections reach both the suite-neutral and the h2spec spelling" do
      env = Map.new(TestWorker.conformance_env(%{"sections" => ["http2/6.5", "hpack"]}))

      assert env["CONFORMANCE_CASES"] == "http2/6.5 hpack"
      assert env["H2SPEC_SECTIONS"] == "http2/6.5 hpack"
    end

    test "cases win over sections when a trigger carries both" do
      env = Map.new(TestWorker.conformance_env(%{"cases" => ["6.*"], "sections" => ["hpack"]}))

      assert env["CONFORMANCE_CASES"] == "6.*"
    end

    test "exclusions travel separately" do
      env = Map.new(TestWorker.conformance_env(%{"exclude_cases" => ["9.*", "12.*"]}))

      assert env["CONFORMANCE_EXCLUDE_CASES"] == "9.* 12.*"
      refute Map.has_key?(env, "CONFORMANCE_CASES")
    end

    test "a plain string is accepted as well as a list" do
      env = Map.new(TestWorker.conformance_env(%{"cases" => "1.* 6.*"}))

      assert env["CONFORMANCE_CASES"] == "1.* 6.*"
    end

    @tag :capture_log
    test "a token h2spec would read as a flag never reaches the runner" do
      env =
        Map.new(
          TestWorker.conformance_env(%{
            "sections" => ["http2/6.5", "-j", "/tmp/x", "hpack -h evil.example"]
          })
        )

      assert env["CONFORMANCE_CASES"] == "http2/6.5 /tmp/x hpack evil.example"
    end
  end

  describe "case patterns" do
    test "case ids of every suite are accepted" do
      for pattern <- ~w(http2/6.5 hpack generic/1 6.* 9.1.1 * protocols SMUG-CL-TE RFC9112-5.1) do
        assert AlterneraProxy.Conformance.valid_case_pattern?(pattern), pattern
      end
    end

    test "flags, separators and oversized tokens are refused" do
      for pattern <- ["-j", "--help", "a b", "a,b", "a\nb", "", String.duplicate("a", 129), nil] do
        refute AlterneraProxy.Conformance.valid_case_pattern?(pattern), inspect(pattern)
      end
    end
  end

  test "a report with status error marks the run :error and carries the message" do
    run = create_run()

    error_report =
      report([], %{"status" => "error", "error" => "no h2spec runner: install h2spec"})

    result = TestWorker.process_conformance_report(run, error_report, @actor)

    assert result.status == :error
    assert result.failure_summary == "no h2spec runner: install h2spec"
    assert result.diff == nil
    assert result.counts == %{total: 0, passed: 0, failed: 0, skipped: 0}
  end
end
