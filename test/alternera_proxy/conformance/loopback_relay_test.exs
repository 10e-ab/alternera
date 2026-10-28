defmodule AlterneraProxy.Conformance.LoopbackRelayTest do
  @moduledoc """
  The relay's contract with the garden: bytes are verbatim in both
  directions, a half-close reaches the other side, and a relay that
  cannot dial its upstream closes the client instead of crashing.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Conformance.LoopbackRelay

  @loopback {127, 0, 0, 1}

  # A tiny upstream: echoes everything until the client half-closes, then
  # sends a trailer and closes. The trailer is how a test can tell that
  # the client's FIN actually arrived here.
  defp start_upstream(on_connect \\ fn _ -> :ok end) do
    # `exit_on_close: false` so THIS socket survives the client's FIN long
    # enough to send the trailer — the same contract the relay honours.
    {:ok, listen} =
      :gen_tcp.listen(0, [
        :binary,
        ip: @loopback,
        active: false,
        reuseaddr: true,
        exit_on_close: false
      ])

    {:ok, port} = :inet.port(listen)
    test = self()

    spawn_link(fn ->
      {:ok, socket} = :gen_tcp.accept(listen)
      {:ok, peer} = :inet.peername(socket)
      send(test, {:upstream_peer, peer})
      on_connect.(socket)
      echo_until_eof(socket)
      :gen_tcp.send(socket, "<trailer>")
      :gen_tcp.close(socket)
    end)

    port
  end

  defp echo_until_eof(socket) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, data} ->
        :gen_tcp.send(socket, data)
        echo_until_eof(socket)

      {:error, _closed} ->
        :ok
    end
  end

  defp start_relay(upstream_port, source_ip \\ @loopback) do
    {:ok, relay} =
      LoopbackRelay.start_link(
        listen_ip: @loopback,
        listen_port: 0,
        connect_port: upstream_port,
        source_ip: source_ip
      )

    relay
  end

  defp recv_all(socket, acc \\ "") do
    case :gen_tcp.recv(socket, 0, 2_000) do
      {:ok, data} -> recv_all(socket, acc <> data)
      {:error, :closed} -> {:closed, acc}
      {:error, :timeout} -> {:timeout, acc}
    end
  end

  test "bytes go through verbatim, both ways, and a client FIN reaches the upstream" do
    upstream = start_upstream()
    relay = start_relay(upstream)

    {:ok, client} =
      :gen_tcp.connect(@loopback, LoopbackRelay.port(relay), [:binary, active: false])

    payload = "POST / HTTP/1.1\r\nHost: a\r\nContent-Length : 34\r\n\r\n" <> <<0, 0x85, 255>>
    :ok = :gen_tcp.send(client, payload)
    assert {:ok, ^payload} = :gen_tcp.recv(client, byte_size(payload), 2_000)

    :ok = :gen_tcp.shutdown(client, :write)
    # The upstream only sends the trailer after it saw EOF; the client only
    # sees `closed` after the upstream's close came back through.
    assert {:closed, "<trailer>"} = recv_all(client)
    LoopbackRelay.stop(relay)
  end

  test "dials the upstream from the configured source address" do
    upstream = start_upstream()
    relay = start_relay(upstream, @loopback)

    {:ok, client} =
      :gen_tcp.connect(@loopback, LoopbackRelay.port(relay), [:binary, active: false])

    :ok = :gen_tcp.send(client, "x")
    assert_receive {:upstream_peer, {@loopback, _port}}, 2_000
    :gen_tcp.close(client)
    LoopbackRelay.stop(relay)
  end

  test "an upstream close is propagated to the client while the client is still open" do
    upstream =
      start_upstream(fn socket ->
        :gen_tcp.send(socket, "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n")
        :gen_tcp.close(socket)
        exit(:normal)
      end)

    relay = start_relay(upstream)

    {:ok, client} =
      :gen_tcp.connect(@loopback, LoopbackRelay.port(relay), [:binary, active: false])

    :ok = :gen_tcp.send(client, "GET / HTTP/1.1\r\n\r\n")

    # A refusal-then-close must arrive as bytes followed by EOF — never as
    # bytes followed by silence, which the garden would classify differently.
    assert {:closed, "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n"} = recv_all(client)
    LoopbackRelay.stop(relay)
  end

  test "an undialable upstream closes the client with no bytes and leaves the relay running" do
    {:ok, dead} = :gen_tcp.listen(0, [:binary, ip: @loopback, active: false])
    {:ok, dead_port} = :inet.port(dead)
    :gen_tcp.close(dead)

    relay = start_relay(dead_port)

    {:ok, client} =
      :gen_tcp.connect(@loopback, LoopbackRelay.port(relay), [:binary, active: false])

    assert {:closed, ""} = recv_all(client)
    assert Process.alive?(relay)
    assert is_integer(LoopbackRelay.port(relay))
    LoopbackRelay.stop(relay)
  end

  test "an unbindable source address is an error per connection, not a crash" do
    upstream = start_upstream()
    # TEST-NET-1 (RFC 5737): never configured on a real interface.
    relay = start_relay(upstream, {192, 0, 2, 1})

    {:ok, client} =
      :gen_tcp.connect(@loopback, LoopbackRelay.port(relay), [:binary, active: false])

    assert {:closed, ""} = recv_all(client)
    assert Process.alive?(relay)
    LoopbackRelay.stop(relay)
  end

  test "stopping the relay releases the port and drops live connections" do
    upstream = start_upstream()
    relay = start_relay(upstream)
    port = LoopbackRelay.port(relay)
    {:ok, client} = :gen_tcp.connect(@loopback, port, [:binary, active: false])
    :ok = :gen_tcp.send(client, "x")
    assert {:ok, "x"} = :gen_tcp.recv(client, 1, 2_000)

    :ok = LoopbackRelay.stop(relay)
    assert {:closed, _} = recv_all(client)

    assert {:error, :econnrefused} =
             :gen_tcp.connect(@loopback, port, [:binary, active: false], 500)
  end

  test "a taken port is a stop reason, not a hang" do
    {:ok, taken} = :gen_tcp.listen(0, [:binary, ip: @loopback, active: false])
    {:ok, port} = :inet.port(taken)
    Process.flag(:trap_exit, true)

    assert {:error, {:listen_failed, @loopback, ^port, :eaddrinuse}} =
             LoopbackRelay.start_link(
               listen_ip: @loopback,
               listen_port: port,
               connect_port: 1,
               source_ip: @loopback
             )

    :gen_tcp.close(taken)
  end

  describe "parse_ip/1" do
    test "accepts dotted v4 and v6" do
      assert {:ok, {127, 0, 0, 3}} = LoopbackRelay.parse_ip("127.0.0.3")
      assert {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} = LoopbackRelay.parse_ip("::1")
    end

    test "names the bad value" do
      assert {:error, message} = LoopbackRelay.parse_ip("127.0.0.three")
      assert message =~ "127.0.0.three"
    end
  end
end
