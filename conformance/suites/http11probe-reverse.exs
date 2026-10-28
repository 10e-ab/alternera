# Http11Probe normative HTTP/1.1 conformance, REVERSE listener — entry
# script for conformance/run_conformance.sh.
#
#     MIX_ENV=dev mix run --no-deps-check --no-start conformance/suites/http11probe-reverse.exs
#
# Topology: a probe container sends 213 raw HTTP/1.1 payloads to the
# proxy's PLAIN reverse listener, which forwards them to a never-refusing
# origin in this BEAM, and scores each response against what RFC 9110/9112
# REQUIRE. Unlike the HTTP Garden suites, the verdict is normative rather
# than differential — and the tool publishes the same corpus's results for
# 40+ other servers, so a run comes with an external yardstick.
#
# PREREQUISITE: conformance/http11probe_prepare.sh must have been run once
# on this machine (it clones the pinned checkout and builds the CLI image —
# ~2 minutes, never inside a run).
#
# Everything interesting lives in AlterneraProxy.Conformance.Http11ProbeRunner
# (compiled, unit-tested), including the environment mapping — see
# `Http11ProbeRunner.opts_from_env/2`.
#
# Environment:
#   API_BASE_URL / PHOENIX_HOST / PHOENIX_PORT   target dashboard (JSON:API)
#   TEST_API_KEY                                 system-test API key
#   TEST_TENANT_ID                               tenant the fixtures are created in
#   CONFORMANCE_REVERSE_HTTP_PORT                plain reverse listener (default 8080)
#   CONFORMANCE_REPORTS_DIR                      default conformance/reports
#   CONFORMANCE_CASES                            ONE category (e.g. Smuggling) or exact
#                                                test ids (SMUG-CHUNK-NEGATIVE)
#   CONFORMANCE_EXCLUDE_CASES                    ids, sections or globs, filtered after the run
#   HTTP11PROBE_IMAGE                            CLI image (default http11probe:<pinned sha>)
#   HTTP11PROBE_GRID                             distilled comparison grid
#   HTTP11PROBE_CASE_TIMEOUT_S                   per-case connect/read timeout (default 5)
#   HTTP11PROBE_TIMEOUT_MS                       hard cap (default 15 min)
#
# Exit code: 0 when the suite executed (the REPORT carries the pass/fail
# counts), 2 when it could not run. The Observatory worker reads the report.

{:ok, _} = Application.ensure_all_started(:req)

alias AlterneraProxy.Conformance.Http11ProbeRunner

case Http11ProbeRunner.opts_from_env(:reverse, log: &IO.puts/1) do
  {:ok, opts} ->
    case Http11ProbeRunner.run(opts) do
      {:ok, report} ->
        IO.puts(
          "Result: #{report["passed"]}/#{report["total"]} passed, " <>
            "#{report["failed"]} failed, #{report["skipped"]} skipped"
        )

        System.halt(0)

      {:error, message} ->
        IO.puts("Result: http11probe-reverse could not run — #{message}")
        System.halt(2)
    end

  {:error, message} ->
    IO.puts("ERROR: #{message}")
    System.halt(2)
end
