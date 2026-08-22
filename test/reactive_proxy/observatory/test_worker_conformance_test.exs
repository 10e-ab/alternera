defmodule ReactiveProxy.Observatory.TestWorkerConformanceTest do
  @moduledoc """
  `TestWorker.process_conformance_report/3` — the report → `TestResult`
  rows → run outcome path for conformance runs, without the runner script:

  - one `TestResult` per case (`test_file` = case id, `test_name` = title,
    detail in `error_message`);
  - status: `:passed` when nothing failed, `:failed` when something did
    (a dashboard, not a gate), `:error` when the suite could not run;
  - the diff against the previous completed run of the same suite AND
    target — new failures / fixed cases — and `nil` when there is none.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Observatory.TestResult
  alias ReactiveProxy.Observatory.TestRun
  alias ReactiveProxy.Observatory.TestWorker

  @actor ReactiveProxy.SystemActor.new()

  defp create_run(attrs \\ %{}) do
    target_name = Map.get(attrs, :target_name, "local-#{System.unique_integer([:positive])}")

    base = %{
      type: :conformance,
      protocol: "h2spec",
      trigger: :manual,
      git_sha: "abc123",
      git_branch: "main",
      config: %{"suite" => "h2spec", "target_snapshot" => %{"name" => target_name}}
    }

    TestRun.create!(Map.merge(base, Map.delete(attrs, :target_name)), actor: @actor)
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
        "suite" => "h2spec",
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

    {:ok, rows} = TestResult.by_run(run.id, actor: @actor)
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

    assert result.failure_summary == "2 failing case(s) (+1 new, −2 fixed)"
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
