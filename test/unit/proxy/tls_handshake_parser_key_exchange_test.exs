defmodule Alternera.Proxy.TlsHandshakeParserKeyExchangeTest do
  @moduledoc """
  The key-exchange facts the passthrough tunnel reads from the cleartext
  hellos: the groups a client offers (its supported_groups) and the group
  the server chose (its key_share). The ClientHellos are this runtime's own,
  captured off a socket, so the test reads what a real client sends,
  post-quantum key share included.
  """
  use ExUnit.Case, async: true

  alias Alternera.Proxy.TlsHandshakeParser

  describe "parse_client_hello/1" do
    test "lists the groups a default client offers, post-quantum first" do
      hello = capture_client_hello([])

      assert {:ok, info} = TlsHandshakeParser.parse_client_hello(hello)
      assert ["X25519MLKEM768" | rest] = info.supported_groups
      assert "x25519" in rest
    end

    test "lists only the classical groups a classical client offers" do
      hello = capture_client_hello(supported_groups: [:x25519, :secp256r1])

      assert {:ok, info} = TlsHandshakeParser.parse_client_hello(hello)
      assert info.supported_groups == ["x25519", "secp256r1"]
    end

    test "leaves GREASE values out" do
      groups = <<0x2A2A::16, 0x11EC::16, 0x001D::16>>
      hello = client_hello_with_extensions(<<10::16, 8::16, 6::16, groups::binary>>)

      assert {:ok, info} = TlsHandshakeParser.parse_client_hello(hello)
      assert info.supported_groups == ["X25519MLKEM768", "x25519"]
    end
  end

  describe "parse_server_hello/1" do
    test "names the group of a TLS 1.3 server's key share" do
      key_share = <<0x11EC::16, 4::16, 1, 2, 3, 4>>
      hello = server_hello_with_extensions(tls13_versions() <> ext(51, key_share))

      assert {:ok, info} = TlsHandshakeParser.parse_server_hello(hello)
      assert info.tls_version == "TLS 1.3"
      assert info.key_exchange == "X25519MLKEM768"
    end

    test "names the group a HelloRetryRequest asks for" do
      hello = server_hello_with_extensions(tls13_versions() <> ext(51, <<0x001D::16>>))

      assert {:ok, info} = TlsHandshakeParser.parse_server_hello(hello)
      assert info.key_exchange == "x25519"
    end

    test "has no group for TLS 1.2, whose key exchange comes later" do
      hello = server_hello_with_extensions(<<>>)

      assert {:ok, info} = TlsHandshakeParser.parse_server_hello(hello)
      assert info.tls_version == "TLS 1.2"
      assert info.key_exchange == nil
    end
  end

  # A ClientHello as `:ssl.connect/3` sends it, read off a plain TCP socket
  # that never answers. The waits are long: on a busy runner the client
  # took more than two seconds to build its key shares and send the hello,
  # and the accept or the read timed out. Nothing waits that long when the
  # hello arrives.
  @wait 30_000

  defp capture_client_hello(ssl_opts) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)

    client =
      Task.async(fn ->
        :ssl.connect(
          ~c"localhost",
          port,
          [verify: :verify_none, versions: [:"tlsv1.3", :"tlsv1.2"]] ++ ssl_opts,
          @wait
        )
      end)

    {:ok, sock} = :gen_tcp.accept(listen, @wait)
    hello = read_record(sock, <<>>)
    :gen_tcp.close(sock)
    :gen_tcp.close(listen)
    Task.shutdown(client, :brutal_kill)
    hello
  end

  # The whole first TLS record, however many reads it takes.
  defp read_record(sock, acc) do
    case acc do
      <<22, _, _, len::16, rest::binary>> when byte_size(rest) >= len ->
        acc

      _ ->
        {:ok, more} = :gen_tcp.recv(sock, 0, @wait)
        read_record(sock, acc <> more)
    end
  end

  defp ext(type, data), do: <<type::16, byte_size(data)::16, data::binary>>

  defp tls13_versions, do: ext(43, <<3, 4>>)

  defp client_hello_with_extensions(extensions) do
    body =
      <<3, 3, 0::256, 0, 2::16, 0x13, 0x01, 1, 0, byte_size(extensions)::16, extensions::binary>>

    record(1, body)
  end

  defp server_hello_with_extensions(extensions) do
    body = <<3, 3, 0::256, 0, 0x13, 0x01, 0, byte_size(extensions)::16, extensions::binary>>
    record(2, body)
  end

  defp record(type, body) do
    handshake = <<type, byte_size(body)::24, body::binary>>
    <<22, 3, 3, byte_size(handshake)::16, handshake::binary>>
  end
end
