# HTTP Garden differential conformance, REVERSE listener — entry script for
# conformance/run_conformance.sh.
#
#     MIX_ENV=dev mix run --no-deps-check --no-start conformance/suites/http-garden-reverse.exs
#
# Topology: a driver container on the garden's compose network sends each
# corpus payload through the reference transducers AND through the proxy's
# PLAIN reverse listener, reading back what each one emitted from an echo
# server, then compares. Tests our H1 request parsing and forwarding
# against what other proxies do with the same bytes.
#
# PREREQUISITE: conformance/http_garden_prepare.sh must have been run once
# on this machine (it clones the pinned garden and builds the reference
# transducers from source — tens of minutes, never inside a run).
#
# Everything interesting lives in AlterneraProxy.Conformance.HttpGardenRunner
# (compiled, unit-tested), including the environment mapping — see
# `HttpGardenRunner.opts_from_env/1`.
#
# Environment:
#   API_BASE_URL / PHOENIX_HOST / PHOENIX_PORT   target dashboard (JSON:API)
#   TEST_API_KEY                                 system-test API key
#   TEST_TENANT_ID                               tenant the fixtures are created in
#   CONFORMANCE_REVERSE_HTTP_PORT                plain reverse listener (default 8080)
#   CONFORMANCE_REPORTS_DIR                      default conformance/reports
#   CONFORMANCE_CASES / CONFORMANCE_EXCLUDE_CASES  groups, ids or globs
#                                                ("trophy", "ours/*chunk*")
#   HTTP_GARDEN_DIR                              vendored checkout
#   HTTP_GARDEN_REFS                             reference transducers
#   HTTP_GARDEN_ECHO_PORT                        echo server (default 56062)
#   HTTP_GARDEN_IMAGE                            driver image (default garden-tools)
#   HTTP_GARDEN_SKIP_QUIRKS                      skip quirk probing (faster, noisier)
#   HTTP_GARDEN_TIMEOUT_MS                       hard cap (default 20 min)
#
# Exit code: 0 when the suite executed (the REPORT carries the pass/fail
# counts), 2 when it could not run. The Observatory worker reads the report.

{:ok, _} = Application.ensure_all_started(:req)

alias AlterneraProxy.Conformance.HttpGardenRunner

case HttpGardenRunner.opts_from_env(log: &IO.puts/1) do
  {:ok, opts} ->
    case HttpGardenRunner.run(opts) do
      {:ok, report} ->
        IO.puts(
          "Result: #{report["passed"]}/#{report["total"]} passed, " <>
            "#{report["failed"]} failed, #{report["skipped"]} skipped"
        )

        System.halt(0)

      {:error, message} ->
        IO.puts("Result: http-garden-reverse could not run — #{message}")
        System.halt(2)
    end

  {:error, message} ->
    IO.puts("ERROR: #{message}")
    System.halt(2)
end
