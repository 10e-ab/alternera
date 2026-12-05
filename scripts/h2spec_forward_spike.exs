# h2spec against the FORWARD proxy port via h2c prior knowledge — the spike
# behind docs/design/H2SPEC_FORWARD_PLAN.md §2.
#
# SUPERSEDED by the h2spec-forward suite (2026-08-23):
#
#     TEST_TENANT_ID=<uuid> ./conformance/run_conformance.sh h2spec-forward
#
# which adds the fixtures, the preflight, the run-validity gates and the
# reverse-baseline comparison. Kept because it reaches the same chain with
# no suite machinery at all, which is what you want when the question is
# "is the chain up".
#
#     SPIKE_REPORTS=/tmp/h2spec SPIKE_SECTIONS="generic" \
#       MIX_ENV=dev mix run --no-deps-check --no-start scripts/h2spec_forward_spike.exs
#
# Topology (split-horizon name, see the plan §4):
#     h2spec (docker) ─► http11probe:PORT ─(--add-host)─► 127.0.0.1:PORT  LoopbackRelay ─► :8888 from 127.0.0.3
#     proxy: :authority http11probe:PORT ─► /etc/hosts ─► 127.0.0.5:PORT  ProbeUpstream
#
# Prerequisites: a live proxy on :8888 started with `http11probe` on the SSRF
# allowlist; `127.0.0.5 http11probe` in /etc/hosts; loopback aliases
# 127.0.0.3 (IP-authed System Test source) and 127.0.0.5; the
# summerwind/h2spec image. SPIKE_GATEWAY is what `host.docker.internal`
# resolves to from INSIDE a container (`docker run --rm --entrypoint getent
# <any image> hosts host.docker.internal`) — `host-gateway` is IPv6 on Docker
# Desktop and would point h2spec at nothing.
#
#   SPIKE_PORT       relay AND origin port (default 18081; must not be 8888)
#   SPIKE_GATEWAY    default 192.168.65.254 (Docker Desktop on this Mac)
#   SPIKE_REPORTS    directory for spike.xml / spike.log (required)
#   SPIKE_SECTIONS   e.g. "generic" or "http2/6.5"; empty = all 147
#   SPIKE_TIMEOUT    h2spec -o seconds (default 3)
{:ok, _} = Application.ensure_all_started(:ssl)
alias Alternera.Conformance.{LoopbackRelay, ProbeUpstream}

port = String.to_integer(System.get_env("SPIKE_PORT", "18081"))
gateway = System.get_env("SPIKE_GATEWAY", "192.168.65.254")
reports = System.get_env("SPIKE_REPORTS") || raise "set SPIKE_REPORTS"
sections = System.get_env("SPIKE_SECTIONS", "") |> String.split(~r/[\s,]+/, trim: true)
timeout = System.get_env("SPIKE_TIMEOUT", "3")
File.mkdir_p!(reports)

{:ok, origin} = ProbeUpstream.start(ip: {127, 0, 0, 5}, port: port)
IO.puts("origin on 127.0.0.5:#{ProbeUpstream.port(origin)}")

{:ok, relay} =
  LoopbackRelay.start(
    listen_ip: {127, 0, 0, 1},
    listen_port: port,
    connect_host: ~c"127.0.0.1",
    connect_port: 8888,
    source_ip: {127, 0, 0, 3}
  )

IO.puts("relay 127.0.0.1:#{port} → 127.0.0.1:8888 from 127.0.0.3")

args =
  [
    "run",
    "--rm",
    "-v",
    "#{reports}:/reports",
    "--add-host",
    "http11probe:#{gateway}",
    "summerwind/h2spec",
    "-h",
    "http11probe",
    "-p",
    Integer.to_string(port),
    "--strict",
    "-o",
    timeout,
    "-j",
    "/reports/spike.xml"
  ] ++ sections

IO.puts("docker " <> Enum.join(args, " "))
{out, status} = System.cmd("docker", args, stderr_to_stdout: true)
File.write!(Path.join(reports, "spike.log"), out)
IO.puts(out)
IO.puts("exit #{status}; origin answered #{ProbeUpstream.request_count(origin)} request(s)")
LoopbackRelay.stop(relay)
ProbeUpstream.stop(origin)
