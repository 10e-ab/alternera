# Autobahn WebSocket conformance, CLIENT role — entry script for
# conformance/run_conformance.sh.
#
#     MIX_ENV=dev mix run --no-deps-check --no-start conformance/suites/autobahn-client.exs
#
# Topology: wstest testeeclient (docker) --ws--> the proxy's PLAIN reverse
# listener --> wstest fuzzingserver (docker, :9001). Tests our upstream
# CLIENT role: the leg WebSocketUpgrade dials and the relay's upstream half.
#
# Everything interesting lives in AlterneraProxy.Conformance.AutobahnRunner
# (compiled, unit-tested), including the environment mapping — see
# `AutobahnRunner.opts_from_env/2`.
#
# Environment:
#   API_BASE_URL / PHOENIX_HOST / PHOENIX_PORT   target dashboard (JSON:API)
#   TEST_API_KEY                                 system-test API key
#   TEST_TENANT_ID                               tenant the fixtures are created in
#   CONFORMANCE_REVERSE_HTTP_PORT                plain reverse listener (default 8080)
#   CONFORMANCE_REPORTS_DIR                      default conformance/reports
#   CONFORMANCE_CASES / CONFORMANCE_EXCLUDE_CASES  e.g. "1.* 6.*" / "9.* 12.* 13.*"
#   AUTOBAHN_IMAGE                               override the pinned docker image
#   CONFORMANCE_FUZZINGSERVER_PORT               published fuzzer port (default 9001)
#   CONFORMANCE_FUZZINGSERVER_PORT               published fuzzer port (default 9001)
#   AUTOBAHN_TIMEOUT_MS                          hard cap (default 45 min)
#
# Exit code: 0 when the suite executed (the REPORT carries the pass/fail
# counts), 2 when it could not run. The Observatory worker reads the report.

{:ok, _} = Application.ensure_all_started(:ssl)
{:ok, _} = Application.ensure_all_started(:req)
{:ok, _} = Application.ensure_all_started(:bandit)

alias AlterneraProxy.Conformance.AutobahnRunner

case AutobahnRunner.opts_from_env(:client, log: &IO.puts/1) do
  {:ok, opts} ->
    case AutobahnRunner.run(opts) do
      {:ok, report} ->
        IO.puts(
          "Result: #{report["passed"]}/#{report["total"]} passed, " <>
            "#{report["failed"]} failed, #{report["skipped"]} skipped"
        )

        System.halt(0)

      {:error, message} ->
        IO.puts("Result: autobahn-client could not run — #{message}")
        System.halt(2)
    end

  {:error, message} ->
    IO.puts("ERROR: #{message}")
    System.halt(2)
end
