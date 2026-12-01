# Http11Probe normative HTTP/1.1 conformance, FORWARD proxy port — entry
# script for conformance/run_conformance.sh.
#
#     MIX_ENV=dev mix run --no-deps-check --no-start conformance/suites/http11probe-forward.exs
#
# The same 213 normative payloads as http11probe-reverse, through the
# FORWARD proxy port, which runs only the lenient head parser
# (`peek_request_headers/1`, colon-less lines DROPPED) in front of the same
# forwarder. Each case is annotated with what the reverse listener did in
# its newest full run, so the report reads as "here is where the two front
# doors disagree".
#
# TOPOLOGY — the probe's `Host` is the address it dialled, and a forward
# proxy DIALS `Host`, so the two ends must resolve the same name to
# different addresses (see Http11ProbeRunner's moduledoc):
#
#     probe container ──► http11probe:P ──► the relay here ──► :8888 from 127.0.0.3
#     the proxy       ──► http11probe:P ──► 127.0.0.5:P (the origin, via /etc/hosts)
#
# PREREQUISITES, each verified by the preflight with a real request:
#   * conformance/http11probe_prepare.sh has been run once (the CLI image);
#   * `mix run system_test/setup_tenants.exs` has bound the source address
#     to an IP-authed proxy user, and the alias is up
#     (macOS: sudo ifconfig lo0 alias 127.0.0.3 up);
#   * the origin's alias is up (macOS: sudo ifconfig lo0 alias 127.0.0.5 up);
#   * `127.0.0.5 http11probe` in the PROXY host's /etc/hosts;
#   * `http11probe@both` on the SSRF allowlist (ssrf_connect_allowlist, or
#     SSRF_CONNECT_ALLOWLIST — a config edit needs a proxy restart).
#
# Environment: as http11probe-reverse, plus
#   PROXY_HOST / PROXY_PORT        the forward proxy (default 127.0.0.1:8888)
#   HTTP11PROBE_PORT               the port BOTH the relay and the origin use (default 18080)
#   HTTP11PROBE_RELAY_BIND         where the relay listens (default: loopback, or the
#                                  docker bridge gateway on Linux)
#   HTTP11PROBE_SOURCE_IP          the relay's source address (default 127.0.0.3)
#   HTTP11PROBE_ORIGIN_IP          where the origin binds (default 127.0.0.5)
#
# Exit code: 0 when the suite executed (the REPORT carries the pass/fail
# counts), 2 when it could not run. The Observatory worker reads the report.

{:ok, _} = Application.ensure_all_started(:req)

alias AlterneraProxy.Conformance.Http11ProbeRunner

case Http11ProbeRunner.opts_from_env(:forward, log: &IO.puts/1) do
  {:ok, opts} ->
    case Http11ProbeRunner.run(opts) do
      {:ok, report} ->
        IO.puts(
          "Result: #{report["passed"]}/#{report["total"]} passed, " <>
            "#{report["failed"]} failed, #{report["skipped"]} skipped"
        )

        System.halt(0)

      {:error, message} ->
        IO.puts("Result: http11probe-forward could not run — #{message}")
        System.halt(2)
    end

  {:error, message} ->
    IO.puts("ERROR: #{message}")
    System.halt(2)
end
