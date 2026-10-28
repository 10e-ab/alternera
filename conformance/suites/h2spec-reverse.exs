# h2spec conformance suite, REVERSE TLS listener — entry script for
# conformance/run_conformance.sh.
#
#     MIX_ENV=dev mix run --no-deps-check --no-start conformance/suites/h2spec-reverse.exs
#
# Everything interesting lives in AlterneraProxy.Conformance.H2specRunner
# (compiled, unit-tested); this file only maps the runner environment
# (TestWorker.build_runner_env/3 contract) onto its options. The same
# runner drives conformance/suites/h2spec-forward.exs, which measures the
# forward proxy port over h2c.
#
# Environment:
#   API_BASE_URL / PHOENIX_HOST / PHOENIX_PORT   target dashboard (JSON:API)
#   TEST_API_KEY                                 system-test API key (tenant_admin)
#   TEST_TENANT_ID                               tenant the fixtures are created in
#   CONFORMANCE_REVERSE_TLS_PORT                 reverse TLS listener (default 8443)
#   CONFORMANCE_REPORTS_DIR                      default conformance/reports
#   H2SPEC                                       explicit h2spec binary (optional)
#   CONFORMANCE_CASES / H2SPEC_SECTIONS          e.g. "http2/6.5 hpack" (optional)
#   H2SPEC_CASE_TIMEOUT                          per-case seconds (default 3)
#
# Exit code: 0 when h2spec executed (the REPORT carries the pass/fail
# counts), 2 when it could not run. The Observatory worker reads the report.

{:ok, _} = Application.ensure_all_started(:ssl)
{:ok, _} = Application.ensure_all_started(:req)
{:ok, _} = Application.ensure_all_started(:bandit)

alias AlterneraProxy.Conformance.H2specRunner

case H2specRunner.opts_from_env(:reverse, log: &IO.puts/1) do
  {:ok, opts} ->
    case H2specRunner.run(opts) do
      {:ok, report} ->
        IO.puts(
          "Result: #{report["passed"]}/#{report["total"]} passed, " <>
            "#{report["failed"]} failed, #{report["skipped"]} skipped"
        )

        System.halt(0)

      {:error, message} ->
        IO.puts("Result: h2spec could not run — #{message}")
        System.halt(2)
    end

  {:error, message} ->
    IO.puts("ERROR: #{message}")
    System.halt(2)
end
