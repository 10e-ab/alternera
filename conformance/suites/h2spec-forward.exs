# h2spec HTTP/2 conformance, FORWARD proxy port (h2c prior knowledge) —
# entry script for conformance/run_conformance.sh.
#
#     MIX_ENV=dev mix run --no-deps-check --no-start conformance/suites/h2spec-forward.exs
#
# The same 147 assertions as the `h2spec` suite, through the forward proxy
# port instead of the reverse TLS listener. What the diff between the two
# reports isolates is the HEADERS **peek loop**
# (`Http2Handler.attempt_streaming_forward/4`) — a second, minimal H2
# endpoint the reverse door does not have, which every frame sent before
# the first HEADERS meets instead of the codec. Each case is annotated with
# what the reverse listener did in its newest full run.
#
# The same entry serves plain h2c, h2c inside the TLS leg and the
# CONNECT-MITM inner H2, so what this suite finds applies to all three.
#
# TOPOLOGY — h2spec sets `:authority` from the host it dialled, and a
# forward proxy DIALS `:authority`, so the two ends must resolve the same
# name to different addresses (see H2specRunner's moduledoc):
#
#     h2spec container ──► http11probe:P ──► the relay here ──► :8888 from 127.0.0.3
#     the proxy        ──► http11probe:P ──► 127.0.0.5:P (the origin, via /etc/hosts)
#
# Docker only: h2spec has ONE host flag, so a native binary cannot separate
# "connect here" from "say this in :authority" and the runner refuses it.
#
# PREREQUISITES, each verified by the preflight with a real h2c exchange:
#   * `mix run system_test/setup_tenants.exs` has bound the source address
#     to an IP-authed proxy user, and the alias is up
#     (macOS: sudo ifconfig lo0 alias 127.0.0.3 up);
#   * the origin's alias is up (macOS: sudo ifconfig lo0 alias 127.0.0.5 up);
#   * `127.0.0.5 http11probe` in the PROXY host's /etc/hosts;
#   * `http11probe@both` on the SSRF allowlist (ssrf_connect_allowlist, or
#     SSRF_CONNECT_ALLOWLIST — a config edit needs a proxy restart).
#
# Environment: as h2spec, plus
#   PROXY_HOST / PROXY_PORT   the forward proxy (default 127.0.0.1:8888)
#   H2SPEC_PORT               the port BOTH the relay and the origin use (default 18081)
#   H2SPEC_TARGET_NAME        the split-horizon name (default http11probe)
#   H2SPEC_RELAY_BIND         where the relay listens (default: loopback, or the
#                             docker bridge gateway on Linux)
#   H2SPEC_SOURCE_IP          the relay's source address (default 127.0.0.3)
#   H2SPEC_ORIGIN_IP          where the origin binds (default 127.0.0.5)
#
# Exit code: 0 when h2spec executed (the REPORT carries the pass/fail
# counts), 2 when it could not run. The Observatory worker reads the report.

{:ok, _} = Application.ensure_all_started(:ssl)
{:ok, _} = Application.ensure_all_started(:req)

alias AlterneraProxy.Conformance.H2specRunner

case H2specRunner.opts_from_env(:forward, log: &IO.puts/1) do
  {:ok, opts} ->
    case H2specRunner.run(opts) do
      {:ok, report} ->
        IO.puts(
          "Result: #{report["passed"]}/#{report["total"]} passed, " <>
            "#{report["failed"]} failed, #{report["skipped"]} skipped"
        )

        System.halt(0)

      {:error, message} ->
        IO.puts("Result: h2spec-forward could not run — #{message}")
        System.halt(2)
    end

  {:error, message} ->
    IO.puts("ERROR: #{message}")
    System.halt(2)
end
