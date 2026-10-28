# HTTP Garden differential conformance, FORWARD proxy port — entry script
# for conformance/run_conformance.sh.
#
#     MIX_ENV=dev mix run --no-deps-check --no-start conformance/suites/http-garden-forward.exs
#
# Same corpus, references and judge as http-garden-reverse, through the
# forward proxy on PROXY_HOST:PROXY_PORT instead of the reverse listener.
# The driver container reaches a relay in THIS BEAM, which re-dials the
# proxy from HTTP_GARDEN_SOURCE_IP (the System Test tenant's IP-authed
# address), and the corpus' `Host: a` is dialed as `a:80` = the garden echo.
#
# PREREQUISITES (the suite's preflight checks each and says which failed):
#   - conformance/http_garden_prepare.sh run once on this machine
#   - HTTP_GARDEN_SOURCE_IP bound to a proxy user in TEST_TENANT_ID
#     (system_test/setup_tenants.exs; macOS: sudo ifconfig lo0 alias 127.0.0.3 up)
#   - `172.31.244.10 a` in /etc/hosts on the proxy host (a containerised
#     proxy copies that file at creation — recreate it after an edit)
#   - `a` on the proxy's SSRF allowlist (ssrf_connect_allowlist / SSRF_CONNECT_ALLOWLIST)
#   - NOT port 80 on the host: the echo owns 80 on a bridge of its own
#
# Everything interesting lives in AlterneraProxy.Conformance.HttpGardenRunner
# (compiled, unit-tested), including the environment mapping — see
# `HttpGardenRunner.opts_from_env/2`.
#
# Environment (in addition to the http-garden-reverse set):
#   PROXY_HOST / PROXY_PORT          the forward proxy (default 127.0.0.1:8888)
#   HTTP_GARDEN_RELAY_PORT           relay port the driver connects to (default 18888)
#   HTTP_GARDEN_RELAY_BIND           relay bind address (127.0.0.1 on macOS, 0.0.0.0 on Linux)
#   HTTP_GARDEN_SOURCE_IP            address the relay dials the proxy from (default 127.0.0.3)
#
# Exit code: 0 when the suite executed (the REPORT carries the pass/fail
# counts), 2 when it could not run. The Observatory worker reads the report.

{:ok, _} = Application.ensure_all_started(:req)

alias AlterneraProxy.Conformance.HttpGardenRunner

case HttpGardenRunner.opts_from_env(:forward, log: &IO.puts/1) do
  {:ok, opts} ->
    case HttpGardenRunner.run(opts) do
      {:ok, report} ->
        IO.puts(
          "Result: #{report["passed"]}/#{report["total"]} passed, " <>
            "#{report["failed"]} failed, #{report["skipped"]} skipped"
        )

        System.halt(0)

      {:error, message} ->
        IO.puts("Result: http-garden-forward could not run — #{message}")
        System.halt(2)
    end

  {:error, message} ->
    IO.puts("ERROR: #{message}")
    System.halt(2)
end
