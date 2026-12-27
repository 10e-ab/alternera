defmodule Alternera.Proxy.PassthroughHelloTest do
  @moduledoc """
  The passthrough tunnel reads the client's SNI and offered groups from its
  cleartext ClientHello, and the version and key exchange from the server's
  ServerHello. A hello that carries a post-quantum key share is over a
  kilobyte and often arrives in two TCP segments; read from its first
  segment alone, it lost those facts. `forward_hello/4` keeps reading until
  the TLS record is whole, forwarding every byte as it comes.
  """
  use ExUnit.Case, async: true

  alias Alternera.Proxy.Connect
  alias Alternera.Proxy.TlsHandshakeParser

  # A busy machine can take seconds to make the hello's post-quantum key share.
  @wait_ms 20_000

  setup do
    {client_side, client_peer} = socket_pair()
    {upstream_side, upstream_peer} = socket_pair()

    on_exit(fn ->
      Enum.each([client_side, client_peer, upstream_side, upstream_peer], &:gen_tcp.close/1)
    end)

    %{
      client: client_side,
      client_peer: client_peer,
      upstream: upstream_side,
      upstream_peer: upstream_peer
    }
  end

  test "a hello in two pieces is collected whole, forwarded, and parses", ctx do
    hello = client_hello()
    assert byte_size(hello) > 1_200, "expected a hello with a post-quantum key share"

    {first, rest} = :erlang.split_binary(hello, 600)
    :ok = :gen_tcp.send(ctx.client_peer, rest)

    assert {:ok, ^hello} = Connect.forward_hello(ctx.client, ctx.upstream, first, "ClientHello")
    assert recv_exactly(ctx.upstream_peer, byte_size(hello)) == hello

    assert {:ok, info} = TlsHandshakeParser.parse_client_hello(hello)
    assert info.sni_hostname == "pq.example.test"
    assert "X25519MLKEM768" in info.supported_groups
  end

  test "a server hello in two pieces is collected whole, forwarded, and parses", ctx do
    hello = post_quantum_server_hello()
    {first, rest} = :erlang.split_binary(hello, 400)
    :ok = :gen_tcp.send(ctx.upstream_peer, rest)

    assert {:ok, ^hello} = Connect.forward_hello(ctx.upstream, ctx.client, first, "ServerHello")
    assert recv_exactly(ctx.client_peer, byte_size(hello)) == hello

    assert {:ok, info} = TlsHandshakeParser.parse_server_hello(hello)
    assert info.tls_version == "TLS 1.3"
    assert info.key_exchange == "X25519MLKEM768"
  end

  test "a whole hello is forwarded without another read", ctx do
    hello = client_hello()

    assert {:ok, ^hello} = Connect.forward_hello(ctx.client, ctx.upstream, hello, "ClientHello")
    assert recv_exactly(ctx.upstream_peer, byte_size(hello)) == hello
  end

  test "a hello cut short is still forwarded as far as it came", ctx do
    {first, _rest} = :erlang.split_binary(client_hello(), 600)
    :gen_tcp.close(ctx.client_peer)

    assert {:ok, ^first} = Connect.forward_hello(ctx.client, ctx.upstream, first, "ClientHello")
    assert recv_exactly(ctx.upstream_peer, 600) == first
  end

  # The ClientHello this runtime sends with its defaults, read off a TCP
  # socket that never answers.
  defp client_hello do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(listen)

    client =
      Task.async(fn ->
        :ssl.connect(
          ~c"localhost",
          port,
          [verify: :verify_none, server_name_indication: ~c"pq.example.test"],
          @wait_ms
        )
      end)

    {:ok, sock} = :gen_tcp.accept(listen, @wait_ms)
    hello = read_record(sock, <<>>)
    :gen_tcp.close(sock)
    :gen_tcp.close(listen)
    Task.shutdown(client, :brutal_kill)
    hello
  end

  defp read_record(_sock, <<22, _, _, len::16, rest::binary>> = acc)
       when byte_size(rest) >= len,
       do: acc

  defp read_record(sock, acc) do
    {:ok, more} = :gen_tcp.recv(sock, 0, @wait_ms)
    read_record(sock, acc <> more)
  end

  # A TLS 1.3 ServerHello choosing X25519MLKEM768: its key share (an
  # X25519 point and an ML-KEM-768 ciphertext) is 1,120 bytes.
  defp post_quantum_server_hello do
    share = <<0x11EC::16, 1_120::16, :binary.copy(<<7>>, 1_120)::binary>>

    extensions =
      <<43::16, 2::16, 3, 4>> <> <<51::16, byte_size(share)::16, share::binary>>

    body = <<3, 3, 0::256, 0, 0x13, 0x01, 0, byte_size(extensions)::16, extensions::binary>>
    handshake = <<2, byte_size(body)::24, body::binary>>
    <<22, 3, 3, byte_size(handshake)::16, handshake::binary>>
  end

  defp socket_pair do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(listen)
    {:ok, a} = :gen_tcp.connect(~c"localhost", port, [:binary, active: false])
    {:ok, b} = :gen_tcp.accept(listen, 2_000)
    :gen_tcp.close(listen)
    {b, a}
  end

  defp recv_exactly(sock, n), do: recv_exactly(sock, n, <<>>)
  defp recv_exactly(_sock, n, acc) when byte_size(acc) >= n, do: acc

  defp recv_exactly(sock, n, acc) do
    {:ok, more} = :gen_tcp.recv(sock, 0, 2_000)
    recv_exactly(sock, n, acc <> more)
  end
end
