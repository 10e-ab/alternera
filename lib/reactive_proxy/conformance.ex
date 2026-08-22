defmodule ReactiveProxy.Conformance do
  @moduledoc """
  Protocol-conformance suites: external, off-the-shelf test suites (h2spec
  today; Autobahn, h1spec, testssl.sh planned) run against a live proxy and
  recorded as Observatory runs of type `:conformance`.

  A conformance run is NOT a system test: the suite is somebody else's
  assertions about the protocol, the interesting output is the per-case
  matrix and how it moved since the previous run, and a red case is a
  finding to triage — not a gate. Hence the separate run type, the
  per-case `TestResult` rows, and the run-to-run diff the worker stores in
  `TestRun.config["diff"]`.

  ## Layout

    * `conformance/run_conformance.sh <suite>` — runner entry point the
      Observatory `TestWorker` spawns (same contract as
      `system_test/run_system_test.sh`: streams output, writes a JSON
      report under `conformance/reports/`, ends with the exit sentinel).
    * `conformance/suites/<suite>.exs` — per-suite `mix run` script; a thin
      shell around the runner module below so the logic is compiled,
      typed, and unit-tested.
    * `ReactiveProxy.Conformance.H2specRunner` — sets up the fixtures
      (reverse site + certificate + OK upstream), executes h2spec, parses
      the JUnit report, tears the fixtures down, writes the report.
    * `ReactiveProxy.Conformance.H2specJunit` — pure JUnit parser.

  ## Report contract (`conformance/reports/conformance_<suite>_<ts>.json`)

  Read by `TestWorker.process_conformance_report/3`:

      {
        "schema": 1,
        "suite": "h2spec",
        "status": "completed" | "error",
        "error": null | "human message",
        "runner": "…",                       # binary path or docker image
        "target": {"host": "localhost", "port": 8443},
        "started_at": iso8601, "finished_at": iso8601,
        "total": n, "passed": n, "failed": n, "skipped": n,
        "cases": [{"id": "http2/5.1/2", "section": "http2/5.1",
                   "title": "…", "status": "pass"|"fail"|"skip",
                   "detail": "expected … | got …", "duration_ms": 3}],
        "artifacts": {"junit": path, "log": path}
      }
  """

  alias ReactiveProxy.Observatory

  @suites [
    %{
      id: "h2spec",
      name: "h2spec",
      description: "HTTP/2 (RFC 7540) + HPACK (RFC 7541) server conformance",
      script: "conformance/suites/h2spec.exs",
      # Where the suite connects: the TLS reverse listener (see the runner
      # moduledoc for why the forward port can't be the target).
      target: "reverse TLS listener"
    }
  ]

  @doc "All known suites, in display order."
  def suites, do: @suites

  @doc "Suite ids (`protocol` values of conformance runs)."
  def suite_ids, do: Enum.map(@suites, & &1.id)

  @doc "Suite definition by id, or nil."
  def suite(id) when is_binary(id), do: Enum.find(@suites, &(&1.id == id))
  def suite(_), do: nil

  def valid_suite?(id), do: suite(id) != nil

  @doc "Default suite for triggers that don't name one."
  def default_suite_id, do: hd(@suites).id

  @doc """
  Directory the runner writes reports to (`<runner_root>/conformance/reports`).
  """
  def reports_dir(root \\ Observatory.runner_root()) do
    Path.join([root, "conformance", "reports"])
  end

  @doc "Regex matching a suite's report file names."
  def report_file_regex(suite_id) do
    ~r/^conformance_#{Regex.escape(suite_id)}_\d{8}_\d{6}\.json$/
  end

  @doc """
  True when the conformance runner tree is present next to the runner root
  (a dev checkout or a runner bundle built with it).
  """
  def runner_available?(root \\ Observatory.runner_root()) do
    File.regular?(Path.join([root, "conformance", "run_conformance.sh"]))
  end
end
