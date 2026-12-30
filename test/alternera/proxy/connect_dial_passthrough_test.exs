defmodule Alternera.Proxy.ConnectDialPassthroughTest do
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

  import Alternera.SecureIngressTestHelpers, only: [without_ssrf_allowlist: 1]

  alias Alternera.Proxy.Connect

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
      :alternera
      |> Application.get_env(:proxy, [])
      |> Keyword.get(
        :port,
        Keyword.get(Application.get_env(:alternera, :proxy_defaults, []), :port, 8888)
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

  # Without a `buffer` a large response is read, and sent on, in small pieces
  # (see the comment at dial_passthrough/3).
  test "one read of the default dial takes up to 64 KiB, or what the setting says" do
    outbound = Application.get_env(:alternera, :outbound)

    on_exit(fn ->
      if outbound,
        do: Application.put_env(:alternera, :outbound, outbound),
        else: Application.delete_env(:alternera, :outbound)
    end)

    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    assert {:ok, upstream} = Connect.dial_passthrough("127.0.0.1", port)
    assert {:ok, [buffer: 65_536]} = :inet.getopts(upstream, [:buffer])
    :gen_tcp.close(upstream)

    Application.put_env(
      :alternera,
      :outbound,
      Keyword.put(outbound || [], :tunnel_read_buffer_bytes, 20_000)
    )

    assert {:ok, upstream} = Connect.dial_passthrough("127.0.0.1", port)
    assert {:ok, [buffer: 20_000]} = :inet.getopts(upstream, [:buffer])

    :gen_tcp.close(upstream)
    :gen_tcp.close(listener)
  end

  # The relay is blocked in its send to the client while the upstream's reads
  # queue in its mailbox, so the reads it lets through at a time bound what a
  # slow client makes it hold.
  test "a client that does not read makes its tunnel hold about 1 MiB, and gets every byte" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    test = self()

    relay =
      spawn_link(fn ->
        {:ok, client} = :gen_tcp.accept(listener, 5_000)
        {:ok, upstream} = Connect.dial_passthrough("127.0.0.1", port)
        send(test, :dialed)
        Connect.tunnel_data(client, upstream, nil, nil, nil)
      end)

    {:ok, client} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    assert_receive :dialed, 5_000
    {:ok, origin} = :gen_tcp.accept(listener, 5_000)

    size = 32 * 1024 * 1024

    sender =
      Task.async(fn ->
        :ok = :gen_tcp.send(origin, :binary.copy("x", size))
        :gen_tcp.close(origin)
      end)

    assert {:blocked, held} = settled(relay)
    assert held <= 16 * 65_536

    assert byte_size(read_to_close(client, [])) == size
    Task.await(sender)
    :gen_tcp.close(listener)
  end

  # What waits in the relay's mailbox once the relay is blocked in a send and
  # the mailbox has not changed for 200 ms. That can be nothing: the send that
  # blocks may be of the last read the relay let through.
  defp settled(relay, last \\ nil, tries \\ 50) do
    Process.sleep(200)

    [messages: messages, current_stacktrace: stack] =
      Process.info(relay, [:messages, :current_stacktrace])

    sending? = Enum.any?(stack, &match?({:prim_inet, :send, _arity, _location}, &1))
    held = Enum.sum(for {:tcp, _socket, data} <- messages, do: byte_size(data))

    cond do
      sending? and held == last -> {:blocked, held}
      tries == 0 -> {:never_settled, held, stack}
      true -> settled(relay, if(sending?, do: held), tries - 1)
    end
  end

  defp read_to_close(socket, acc) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, data} -> read_to_close(socket, [acc | data])
      {:error, :closed} -> IO.iodata_to_binary(acc)
    end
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
