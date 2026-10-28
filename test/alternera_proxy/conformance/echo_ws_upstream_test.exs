defmodule AlterneraProxy.Conformance.EchoWsUpstreamTest do
  @moduledoc """
  The Autobahn server-role fixture upstream. What matters is that it
  actually echoes and that it NEGOTIATES permessage-deflate — if it does
  not, every 12.* / 13.* case comes back `UNIMPLEMENTED` and the half of
  the suite that exercises RFC 7692 through the relay is silently skipped.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Conformance.EchoWsUpstream

  @ws_key "dGhlIHNhbXBsZSBub25jZQ=="

  setup do
    {:ok, pid, port} = EchoWsUpstream.start_link()
    on_exit(fn -> if Process.alive?(pid), do: EchoWsUpstream.stop(pid) end)
    %{port: port}
  end

  defp connect(port) do
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 5_000)
    socket
  end

  defp handshake(socket, extra_headers \\ "") do
    request =
      "GET /ws HTTP/1.1\r\n" <>
        "Host: 127.0.0.1\r\n" <>
        "Upgrade: websocket\r\n" <>
        "Connection: Upgrade\r\n" <>
        "Sec-WebSocket-Key: #{@ws_key}\r\n" <>
        "Sec-WebSocket-Version: 13\r\n" <> extra_headers <> "\r\n"

    :ok = :gen_tcp.send(socket, request)
    {:ok, response} = :gen_tcp.recv(socket, 0, 5_000)
    response
  end

  # Minimal masked client frame (payloads here are always < 126 bytes).
  defp client_frame(opcode, payload) do
    mask = :crypto.strong_rand_bytes(4)
    masked = unmask(payload, mask)
    <<1::1, 0::3, opcode::4, 1::1, byte_size(payload)::7, mask::binary, masked::binary>>
  end

  defp unmask(data, mask) do
    data
    |> :binary.bin_to_list()
    |> Enum.with_index()
    |> Enum.map(fn {byte, index} ->
      Bitwise.bxor(byte, :binary.at(mask, rem(index, 4)))
    end)
    |> :binary.list_to_bin()
  end

  defp read_server_frame(socket) do
    {:ok, <<fin::1, _rsv::3, opcode::4, 0::1, length::7>>} = :gen_tcp.recv(socket, 2, 5_000)

    payload =
      if length == 0 do
        <<>>
      else
        {:ok, bytes} = :gen_tcp.recv(socket, length, 5_000)
        bytes
      end

    %{fin: fin, opcode: opcode, payload: payload}
  end

  test "completes the RFC 6455 handshake", %{port: port} do
    response = port |> connect() |> handshake()

    assert response =~ "HTTP/1.1 101"
    assert String.downcase(response) =~ "upgrade: websocket"
    assert response =~ "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
  end

  test "echoes a text frame back with the same opcode and payload", %{port: port} do
    socket = connect(port)
    handshake(socket)

    :ok = :gen_tcp.send(socket, client_frame(0x1, "hello autobahn"))

    assert %{opcode: 0x1, payload: "hello autobahn", fin: 1} = read_server_frame(socket)
  end

  test "echoes a binary frame as binary", %{port: port} do
    socket = connect(port)
    handshake(socket)

    :ok = :gen_tcp.send(socket, client_frame(0x2, <<0, 1, 2, 250>>))

    assert %{opcode: 0x2, payload: <<0, 1, 2, 250>>} = read_server_frame(socket)
  end

  test "negotiates permessage-deflate when the client offers it", %{port: port} do
    response =
      port
      |> connect()
      |> handshake("Sec-WebSocket-Extensions: permessage-deflate\r\n")

    assert response =~ "HTTP/1.1 101"
    assert String.downcase(response) =~ "sec-websocket-extensions: permessage-deflate"
  end

  test "answers non-upgrade requests with 200 so a stray probe is not an error", %{port: port} do
    socket = connect(port)
    :ok = :gen_tcp.send(socket, "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
    {:ok, response} = :gen_tcp.recv(socket, 0, 5_000)

    assert response =~ "HTTP/1.1 200"
  end
end
