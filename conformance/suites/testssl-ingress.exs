# testssl.sh TLS conformance, SECURE INGRESS target — entry script for
# conformance/run_conformance.sh.
#
#     MIX_ENV=dev mix run --no-deps-check --no-start conformance/suites/testssl-ingress.exs
#
# Topology: testssl.sh (docker or a local script) --TLS--> the proxy port
# :8888, which serves TLS through AlterneraProxy.Proxy.SecureIngress.
#
# This suite creates NO fixtures and makes NO dashboard calls: the proxy
# port already speaks TLS (`provision_endpoint_cert: true`), so there is
# nothing to set up and TEST_API_KEY / TEST_TENANT_ID are not required.
#
# Everything interesting lives in AlterneraProxy.Conformance.TestsslRunner
# (compiled, unit-tested), including the environment mapping — see
# `TestsslRunner.opts_from_env/2`.
#
# Environment:
#   PROXY_HOST / PROXY_PORT                      proxy port (default 127.0.0.1:8888)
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

alias AlterneraProxy.Conformance.TestsslRunner

case TestsslRunner.opts_from_env(:ingress, log: &IO.puts/1) do
  {:ok, opts} ->
    case TestsslRunner.run(opts) do
      {:ok, report} ->
        IO.puts(
          "Result: #{report["passed"]}/#{report["total"]} passed, " <>
            "#{report["failed"]} failed, #{report["skipped"]} skipped"
        )

        System.halt(0)

      {:error, message} ->
        IO.puts("Result: testssl-ingress could not run — #{message}")
        System.halt(2)
    end

  {:error, message} ->
    IO.puts("ERROR: #{message}")
    System.halt(2)
end
