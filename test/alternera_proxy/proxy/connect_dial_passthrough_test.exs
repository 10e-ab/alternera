defmodule AlterneraProxy.Proxy.ConnectDialPassthroughTest do
  @moduledoc """
  `Connect.dial_passthrough/3` is the ONE blind-relay dialer both front doors
  use (plain `handle_passthrough_connect/6`, the handshake-fallback tunnel,
  and the TLS leg's `SecureIngress.passthrough_relay/5`), so the SSRF
  allowlist cannot be skipped or misplaced by a relay. Pinned here because
  the plain CONNECT door has no in-process ExUnit harness (it is covered by
  system_test/), and the TLS leg's integration tests only see the wire.

  async: false — it empties the VM-global `:ssrf_connect_allowlist`.
  """
  use ExUnit.Case, async: false

  import AlterneraProxy.SecureIngressTestHelpers, only: [without_ssrf_allowlist: 1]

  alias AlterneraProxy.Proxy.Connect

  test "a loopback target outside the allowlist is refused before any dial" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    without_ssrf_allowlist(fn ->
      assert {:error, {:ssrf_blocked, :loopback_address}} =
               Connect.dial_passthrough("127.0.0.1", port, client_ip: "10.0.0.9")
    end)

    # Nothing was dialed: the listener's backlog is empty.
    assert {:error, :timeout} = :gen_tcp.accept(listener, 50)
    :gen_tcp.close(listener)
  end

  # Loopback is on the test allowlist, so only the self-loop guard stands
  # between a blind tunnel and the proxy's own forward port.
  test "a tunnel to the proxy's own forward port is refused, allowlisted or not" do
    forward_port =
      :alternera_proxy
      |> Application.get_env(:proxy, [])
      |> Keyword.get(
        :port,
        Keyword.get(Application.get_env(:alternera_proxy, :proxy_defaults, []), :port, 8888)
      )

    assert {:error, {:ssrf_blocked, :self_loop}} =
             Connect.dial_passthrough("127.0.0.1", forward_port, client_ip: "10.0.0.9")

    assert {:error, {:ssrf_blocked, :self_loop}} =
             Connect.dial_passthrough("localhost", forward_port)

    # Another host on the same port NUMBER is a real service, not this node:
    # it is not a self-loop (TEST-NET-1 is on no allowlist, so the SSRF guard
    # or the dial answers instead).
    assert {:error, reason} = Connect.dial_passthrough("192.0.2.1", forward_port, timeout: 200)
    refute reason == {:ssrf_blocked, :self_loop}
  end

  test "an allowlisted target is dialed with the requested socket options" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    assert {:ok, upstream} = Connect.dial_passthrough("127.0.0.1", port)
    assert {:ok, _accepted} = :gen_tcp.accept(listener, 1_000)
    # `:inet.getopts/2` reports `packet: :raw` as `0`.
    assert {:ok, [packet: 0, active: false]} = :inet.getopts(upstream, [:packet, :active])

    :gen_tcp.close(upstream)
    :gen_tcp.close(listener)
  end

  # The relay forwards each read as one write, so with Nagle on a request
  # whose head and body arrive separately stalls on the origin's delayed ACK
  # (42 ms per request on Linux — see the comment at dial_passthrough/3).
  test "the default dial has Nagle off" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    assert {:ok, upstream} = Connect.dial_passthrough("127.0.0.1", port)
    assert {:ok, [nodelay: true]} = :inet.getopts(upstream, [:nodelay])

    :gen_tcp.close(upstream)
    :gen_tcp.close(listener)
  end

  test "a dial failure is tagged separately from an SSRF refusal" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, dead_port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)

    assert {:error, {:connect_failed, :econnrefused}} =
             Connect.dial_passthrough("127.0.0.1", dead_port, timeout: 1_000)
  end

  test "the 403 both legs answer is one literal" do
    assert Connect.ssrf_refusal_response() ==
             "HTTP/1.1 403 Forbidden\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\nAccess denied\n"
  end
end
