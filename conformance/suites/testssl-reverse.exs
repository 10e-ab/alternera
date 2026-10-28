# testssl.sh TLS conformance, REVERSE LISTENER target — entry script for
# conformance/run_conformance.sh.
#
#     MIX_ENV=dev mix run --no-deps-check --no-start conformance/suites/testssl-reverse.exs
#
# Topology: testssl.sh (docker or a local script) --TLS--> the reverse TLS
# listener :8443 (a site created for the run) --> an in-process Bandit
# OK upstream.
#
# Unlike the ingress suite this one DOES create fixtures — a reverse site,
# an upstream, and a certificate signed by a CA minted for the run. The
# scanner is told to trust only that CA, which makes the chain-of-trust
# check a real one: it passes only if the listener serves the intermediate
# it was given.
#
# Everything interesting lives in AlterneraProxy.Conformance.TestsslRunner
# (compiled, unit-tested), including the environment mapping — see
# `TestsslRunner.opts_from_env/2`.
#
# Environment:
#   API_BASE_URL / PHOENIX_HOST / PHOENIX_PORT   target dashboard (JSON:API)
#   TEST_API_KEY                                 system-test API key
#   TEST_TENANT_ID                               tenant the fixtures are created in
#   CONFORMANCE_REVERSE_TLS_PORT                 reverse TLS listener (default 8443)
#   CONFORMANCE_REPORTS_DIR                      default conformance/reports
#   CONFORMANCE_CASES / CONFORMANCE_EXCLUDE_CASES  testssl SECTION names, e.g.
#                                                "protocols vulnerabilities"
#   TESTSSL                                      explicit testssl.sh path
#   TESTSSL_IMAGE                                override the pinned docker image
#   TESTSSL_TIMEOUT_MS                           hard cap (default 20 min)
#
# Exit code: 0 when the scan executed (the REPORT carries the pass/fail
# counts), 2 when it could not run. The Observatory worker reads the report.

{:ok, _} = Application.ensure_all_started(:ssl)
{:ok, _} = Application.ensure_all_started(:req)
{:ok, _} = Application.ensure_all_started(:bandit)

alias AlterneraProxy.Conformance.TestsslRunner

case TestsslRunner.opts_from_env(:reverse, log: &IO.puts/1) do
  {:ok, opts} ->
    case TestsslRunner.run(opts) do
      {:ok, report} ->
        IO.puts(
          "Result: #{report["passed"]}/#{report["total"]} passed, " <>
            "#{report["failed"]} failed, #{report["skipped"]} skipped"
        )

        System.halt(0)

      {:error, message} ->
        IO.puts("Result: testssl-reverse could not run — #{message}")
        System.halt(2)
    end

  {:error, message} ->
    IO.puts("ERROR: #{message}")
    System.halt(2)
end
